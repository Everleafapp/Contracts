// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {ERC20Burnable} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {Dex, DexBase, DexCallback, IDexManager, BalanceDelta, Currency} from "@dex/Dex.sol";
import {LeafConstants as C} from "./libraries/LeafConstants.sol";
import {LaunchType, TeamShare} from "./interfaces/ILeafLaunchpad.sol";

/// @notice The factory's admin, read live so an admin hand-over applies here too.
interface IFactoryAdmin {
    function admin() external view returns (address);
}

/// @notice What the vault reads from the hook.
interface IHookView {
    function sniperWindowEnd(address token) external view returns (uint256);
    function graduated(address token) external view returns (bool);
    function locker() external view returns (address);
}

/// @notice The locker's one entry point for the vault: adds a Liquidity coin's pot to its pool.
interface ILockerLiquidity {
    function addPotLiquidity(address token, uint256 amount) external returns (uint128 liquidity, uint256 used);
}

/// @title LeafFeeVault
/// @notice Holds every Leaf trading fee and pays it out, in each token's quote currency (the native coin or the
///         ERC-20 it is paired with). Each swap's tax is split on arrival: the coin gets 50% of its tier, the hot
///         wallet 20% of the tier, and the platform wallet everything else the trade paid (30% of the tier and all of
///         a sniper fee above the tier). The coin's part goes by the launch type picked at launch and locked (see
///         `LaunchType`):
///           - Direct, paid only to wallets fixed at launch: Creator, Team, Treasury, Cause, and the creator half of
///             Repo and Fork. Neither the admin nor the distributor can move this money.
///           - Escrow only: a Person pot moves only to the escrow balance of the account fixed at launch, and a
///             Crosschain pot only through the escrow's bridge release (or to its creator). The distributor cannot
///             withdraw either to an address.
///           - Burn: never held here. The hook spends it inside the same trade, buying the coin and burning it.
///           - Pots, kept per coin and tagged by the coin's type, paid out or spent by the distributor under the
///             type's on-chain rule: Holders, Top10 (at most 10 wallets a payout), Person and Jackpot (one wallet a
///             payout), Repo and Bagwork (any wallets), Cashback (credited to traders, who claim it themselves),
///             Buyback (bought and burned), Liquidity (bought and burned before graduation, added to the pool's
///             locked liquidity after it) and the parent half of Fork (spent buying the parent coin and burning it).
///         The platform share and the hot wallet's share each go to one wallet (anyone can sweep either). Launch fees
///         are in the native coin, straight to the platform wallet.
/// @dev Fees arrive as ERC-6909 claims on the DEX's settlement contract, minted by the hook during the swap, so this
///      vault's whole balance is claims, tracked per currency (`totalOwed[currency]`). A payout burns the claim and
///      takes the currency straight to the recipient.
///
///      Each token has one number for its coin part (`coinOwed`: the direct balance or the pot), plus `creatorOwed`
///      for the creator half on Repo and Fork. On a Team coin the wallets and their bps are fixed at launch, so a
///      member's lifetime earnings follow from `teamAccrued` and a claim touches nothing but that member's
///      `memberPaid`. Every pot call carries the coin's `potNonce`, so a call that landed can never run twice.
///
///      Creator role: changes by its own two-step hand-off (the unclaimed balance moves with the role) or by a takeover
///      (creator manager proposes, `reassignNotice` passes, the factory admin can cancel, the new creator accepts;
///      the old creator keeps what it earned as `legacyOwed`). Only Creator, Repo and Fork pay the role; on other
///      types it is attribution.
contract LeafFeeVault is DexCallback, ReentrancyGuardTransient {
    /// @dev The `Paid` event's role. The first fifteen are the first fifteen launch types, in the same order, so a pot
    ///      payout's role is its coin's type; Creator is also the creator half of Repo and Fork, and a creator's own
    ///      claim of a Crosschain pot. New roles go at the end and none ever moves: `Hot` is the hot wallet's share,
    ///      `Crosschain` a Crosschain pot leaving through the escrow (launch type 15 is role 18).
    enum Role {
        Creator,
        Team,
        Treasury,
        Holders,
        Buyback,
        Burn,
        Liquidity,
        Cashback,
        Top10,
        Cause,
        Person,
        Repo,
        Fork,
        Bagwork,
        Jackpot,
        Platform,
        Legacy,
        Hot,
        Crosschain
    }

    /// @dev One slot: all a launch of the default type writes here.
    struct Coin {
        address creator;
        LaunchType launchType;
        uint16 taxBps;
    }

    struct Reassignment {
        address to;
        uint64 eta; // the earliest time `to` can accept
        uint32 epoch; // `managerEpoch` when proposed; a replaced manager's proposals can no longer be accepted
    }

    struct Payout {
        Currency currency;
        address to;
        uint256 amount;
    }

    /// @notice The longest takeover notice a deployment can use.
    uint256 public constant MAX_REASSIGN_NOTICE = 7 days;
    /// @notice How long a takeover stays acceptable once its notice has run out.
    uint256 public constant REASSIGN_WINDOW = 7 days;

    uint8 private constant OP_PAY = 0;
    uint8 private constant OP_BUY = 1;
    uint8 private constant OP_LIQUIDITY = 2;

    /// @notice LeafHook: credits every trading fee.
    address public immutable hook;
    /// @notice LeafFactory: registers tokens and credits launch fees.
    address public immutable factory;
    /// @notice LeafEscrow: the only caller that can move a Person or Crosschain pot, and the distributor's route for
    ///         pot payouts addressed to an account instead of a wallet.
    address public immutable escrow;
    /// @notice How long a takeover proposal waits before the new creator can accept it (24 hours on mainnet).
    uint256 public immutable reassignNotice;

    /// @notice Receives the platform share. Set at deploy; the factory admin can rotate it.
    address public platform;
    /// @notice Proposes takeovers. Set by the factory admin.
    address public creatorManager;
    /// @notice Bumped each time the creator manager is replaced. Proposals from an earlier epoch are void.
    uint32 public managerEpoch;
    /// @notice Pays out and spends the pots. Set by the factory admin.
    address public distributor;

    mapping(address token => Coin) internal _coins;
    mapping(address token => address) public pendingCreator;
    /// @notice The open takeover proposal of each token, if any.
    mapping(address token => Reassignment) public reassignment;
    /// @notice The currency each token's fees are in: its pool's quote (address 0 = the native coin).
    mapping(address token => Currency) public quoteOf;
    /// @notice Fixed at launch: the Treasury or Cause wallet, or the parent coin of a Fork. 0 on other types.
    mapping(address token => address) public beneficiaryOf;
    /// @notice Fixed at launch: the hash of the X or GitHub account (Person) or the GitHub repo (Repo). 0 otherwise.
    mapping(address token => bytes32) public refOf;

    /// @notice The platform share, unpaid and lifetime paid.
    mapping(address token => uint256) public platformOwed;
    mapping(address token => uint256) public platformPaid;
    /// @notice The coin's part, unpaid: the creator's, team's, treasury's or cause's balance, or the type's pot (always
    ///         0 on Burn, whose part never reaches the vault).
    mapping(address token => uint256) public coinOwed;
    /// @notice The creator half on Repo and Fork, unpaid.
    mapping(address token => uint256) public creatorOwed;
    /// @notice Lifetime amounts paid straight to wallets fixed at launch: creator, team, treasury, cause, former
    ///         creator.
    mapping(address token => uint256) public directPaid;
    /// @notice Lifetime amounts paid out of, credited from or spent from the pot.
    mapping(address token => uint256) public potPaid;
    /// @notice The nonce the next pot call for a token must carry. A call that went through cannot run again, so a
    ///         bot that does not know whether its transaction landed can always just send it again.
    mapping(address token => uint256) public potNonce;
    /// @notice Lifetime launch fees, per token, in the native coin (paid straight to the platform wallet).
    mapping(address token => uint256) public launchFeePaid;

    /// @notice Creator fees a replaced creator earned before a takeover, per token and wallet.
    mapping(address token => mapping(address wallet => uint256)) public legacyOwed;
    /// @notice Sum of `legacyOwed` over every wallet, per token.
    mapping(address token => uint256) public legacyTotal;

    /// @dev Team wallets and bps, fixed at launch: (wallet << 16) | bps. Wallet 0 takes the rounding remainder.
    mapping(address token => uint256[]) internal _team;
    /// @notice The team's lifetime earnings.
    mapping(address token => uint256) public teamAccrued;
    /// @notice What each team wallet has been paid so far.
    mapping(address token => mapping(address wallet => uint256)) public memberPaid;

    /// @notice Cashback credited to a trader and not yet claimed.
    mapping(address token => mapping(address trader => uint256)) public cashbackOf;
    /// @notice Sum of `cashbackOf` over every trader, per token.
    mapping(address token => uint256) public cashbackTotal;

    /// @notice Sum of everything owed in `currency`, across tokens and roles. Always equals this contract's ERC-6909
    ///         claim for that currency (more only if someone gifts claims).
    mapping(Currency currency => uint256) public totalOwed;

    /// @notice Receives the hot wallet's share (20% of each coin's tier). Set at deploy; the factory admin can rotate it.
    address public hot;
    /// @notice The hot wallet's share, unpaid and lifetime paid.
    mapping(address token => uint256) public hotOwed;
    mapping(address token => uint256) public hotPaid;

    event TokenRegistered(address indexed token, address indexed creator, Currency quote, LaunchType launchType);
    event TeamSet(address indexed token, address[] wallets, uint16[] bps);
    /// @notice The launch's fixed target: a Treasury or Cause wallet, a Fork's parent coin, a Person or Repo hash.
    event BeneficiarySet(address indexed token, LaunchType indexed launchType, address beneficiary, bytes32 ref);
    /// @notice A swap's fee split: `platform` + `hot` + `coin` is the whole fee. On Burn, `coin` is what the hook burns.
    event FeeCredited(address indexed token, uint256 platform, uint256 hot, uint256 coin);
    event LaunchFeePaid(address indexed token, address indexed to, uint256 amount);
    /// @notice Money left the vault (or, with `to` = 0, was spent on chain from a pot).
    event Paid(address indexed token, Role indexed role, address indexed to, uint256 amount);
    /// @notice A buyback (Buyback, or Liquidity before graduation) spent `quoteSpent` of the pot and burned
    ///         `tokensBurned`. `potAfter` is the pot after the buyback's own tax came back to it.
    event BuybackBurned(
        address indexed token, uint256 indexed nonce, uint256 quoteSpent, uint256 tokensBurned, uint256 potAfter
    );
    /// @notice A Fork's pot bought `parentBurned` of its parent coin with `quoteSpent` and burned it.
    event ParentBurned(
        address indexed token,
        address indexed parent,
        uint256 indexed nonce,
        uint256 quoteSpent,
        uint256 parentBurned,
        uint256 potAfter
    );
    /// @notice A Liquidity coin's pot added `quoteAdded` to its pool as locked liquidity.
    event LiquidityAdded(
        address indexed token, uint256 indexed nonce, uint256 quoteAdded, uint128 liquidity, uint256 potAfter
    );
    /// @notice The distributor credited `amount` of a Cashback coin's pot to `trader`, who can now claim it.
    event CashbackCredited(address indexed token, address indexed trader, uint256 indexed nonce, uint256 amount);
    event CreatorOffered(address indexed token, address indexed from, address indexed to);
    event CreatorAccepted(address indexed token, address indexed to);
    event Skimmed(address indexed to, Currency indexed currency, uint256 claims, uint256 native);
    event PlatformSet(address platform);
    event HotSet(address hot);
    event CreatorManagerSet(address indexed previous, address indexed current);
    event DistributorSet(address indexed previous, address indexed current);
    event ReassignProposed(address indexed token, address indexed from, address indexed to, uint256 eta);
    event ReassignCancelled(address indexed token, address indexed to, address indexed by);
    event CreatorReassigned(address indexed token, address indexed from, address indexed to, uint256 legacy);

    error NotAuthorized();
    error NotCreator();
    error NotPendingCreator();
    error AlreadyRegistered();
    error NothingToClaim();
    error SkimFailed();
    error LaunchFeeFailed();
    error InvalidNotice();
    error NotCreatorManager();
    error NotAdminOrManager();
    error NotDistributor();
    error UnknownToken();
    error InvalidReassign();
    error NoReassign();
    error NoticeRunning();
    error ReassignExpired();
    error AmountTooHigh();
    error StaleReassign();
    error WrongCurrency();
    error WrongLaunchType();
    error LengthMismatch();
    error TooManyRecipients();
    error StaleNonce();
    error Expired();
    error ZeroAmount();
    error Slippage();
    error SniperWindowOpen();
    error NotGraduated();
    error AlreadyGraduated();

    modifier onlyCreator(address token) {
        if (msg.sender != _coins[token].creator) revert NotCreator();
        _;
    }

    modifier onlyFactoryAdmin() {
        if (msg.sender != IFactoryAdmin(factory).admin()) revert NotAuthorized();
        _;
    }

    modifier onlyDistributor() {
        if (msg.sender != distributor) revert NotDistributor();
        _;
    }

    /// @param poolManager_ The chain's pool manager.
    /// @param platform_ Platform recipient.
    /// @param hot_ Hot wallet recipient.
    /// @param hook_ LeafHook (credits trading fees).
    /// @param factory_ LeafFactory (registers tokens, credits launch fees; its admin governs roles and takeovers).
    /// @param escrow_ LeafEscrow (account balances and cross-chain releases).
    /// @param creatorManager_ First creator manager.
    /// @param distributor_ First distributor (pays out and spends the pots).
    /// @param reassignNotice_ Takeover notice in seconds, 1 second to 7 days (the mainnet deploy uses 24 hours).
    constructor(
        IDexManager poolManager_,
        address platform_,
        address hot_,
        address hook_,
        address factory_,
        address escrow_,
        address creatorManager_,
        address distributor_,
        uint256 reassignNotice_
    ) DexBase(poolManager_) {
        if (
            platform_ == address(0) || hot_ == address(0) || hook_ == address(0) || factory_ == address(0)
                || escrow_ == address(0) || creatorManager_ == address(0) || distributor_ == address(0)
        ) revert ZeroAddress();
        if (reassignNotice_ == 0 || reassignNotice_ > MAX_REASSIGN_NOTICE) revert InvalidNotice();
        platform = platform_;
        hot = hot_;
        hook = hook_;
        factory = factory_;
        escrow = escrow_;
        reassignNotice = reassignNotice_;
        creatorManager = creatorManager_;
        distributor = distributor_;
        emit PlatformSet(platform_);
        emit HotSet(hot_);
        emit CreatorManagerSet(address(0), creatorManager_);
        emit DistributorSet(address(0), distributor_);
    }

    // ---------------------------------------------------------------------
    // Crediting
    // ---------------------------------------------------------------------

    /// @notice Records a token's creator, quote, launch type, team and fixed target.
    /// @dev Callable by the factory only, once per token. The factory has checked the type's terms.
    function registerToken(
        address token,
        address creator,
        Currency quote,
        LaunchType launchType,
        TeamShare[] calldata teamShares,
        uint16 taxBps,
        address beneficiary,
        bytes32 ref
    ) external {
        if (msg.sender != factory) revert NotAuthorized();
        if (creator == address(0)) revert ZeroAddress();
        if (_coins[token].creator != address(0)) revert AlreadyRegistered();
        _coins[token] = Coin(creator, launchType, taxBps);
        // The native coin is address 0, so the default launch writes no quote.
        if (Currency.unwrap(quote) != address(0)) quoteOf[token] = quote;
        emit TokenRegistered(token, creator, quote, launchType);
        if (teamShares.length != 0) _storeTeam(token, teamShares);
        if (beneficiary != address(0) || ref != bytes32(0)) {
            if (beneficiary != address(0)) beneficiaryOf[token] = beneficiary;
            if (ref != bytes32(0)) refOf[token] = ref;
            emit BeneficiarySet(token, launchType, beneficiary, ref);
        }
    }

    function _storeTeam(address token, TeamShare[] calldata teamShares) internal {
        uint256[] storage shares = _team[token];
        address[] memory wallets = new address[](teamShares.length);
        uint16[] memory bps = new uint16[](teamShares.length);
        for (uint256 i; i < teamShares.length; ++i) {
            wallets[i] = teamShares[i].wallet;
            bps[i] = teamShares[i].bps;
            shares.push((uint256(uint160(teamShares[i].wallet)) << 16) | teamShares[i].bps);
        }
        emit TeamSet(token, wallets, bps);
    }

    /// @notice Books a trading fee the hook is minting to this vault as a claim on `currency`, charged at `rate` pips:
    ///         50% of the coin's tier for the coin, 20% of the tier for the hot wallet, the rest for the platform
    ///         wallet (30% of the tier, and everything a sniper fee adds above it); the coin's part by launch type.
    /// @dev Callable by the hook only. No external calls, so it can never make a swap fail (the currency always
    ///      matches: the hook mints in the pool's currency0, which is the token's registered quote). `fee * share / rate`
    ///      is that share of the tier in all four swap modes, since `fee` is `rate` of the gross quote leg in all of
    ///      them. The hook's rate is never under the tier, so the coin's and the hot wallet's parts together are at
    ///      most 70% of the fee and the subtraction cannot underflow. Both round down; the platform takes the rounding.
    /// @return burnQuote On Burn, the coin's part: the hook keeps it, mints only the rest here, and spends it buying the
    ///         coin and burning it in the same swap. 0 on every other type.
    function credit(address token, Currency currency, uint256 fee, uint24 rate) external returns (uint256 burnQuote) {
        if (msg.sender != hook) revert NotAuthorized();
        if (!(currency == quoteOf[token])) revert WrongCurrency();
        Coin storage c = _coins[token];
        LaunchType launchType = c.launchType;
        uint256 tier = uint256(c.taxBps) * C.PIPS_PER_BPS;
        uint256 coin = fee * (tier * C.COIN_TAX_BPS / C.BPS) / rate;
        uint256 toHot = fee * (tier * C.HOT_TAX_BPS / C.BPS) / rate;
        uint256 toPlatform = fee - coin - toHot;
        platformOwed[token] += toPlatform;
        hotOwed[token] += toHot;
        emit FeeCredited(token, toPlatform, toHot, coin);
        if (launchType == LaunchType.Burn) {
            totalOwed[currency] += fee - coin;
            return coin;
        }
        totalOwed[currency] += fee;
        if (coin == 0) return 0;
        if (launchType == LaunchType.Repo || launchType == LaunchType.Fork) {
            uint256 toCreator = coin * C.SPLIT_CREATOR_BPS / C.BPS;
            creatorOwed[token] += toCreator;
            coinOwed[token] += coin - toCreator;
        } else {
            coinOwed[token] += coin;
            if (launchType == LaunchType.Team) teamAccrued[token] += coin;
        }
    }

    /// @notice Pays a launch fee (`msg.value`, the native coin) straight to the platform wallet and records it.
    /// @dev Callable by the factory only. The platform wallet must accept the native coin.
    function creditLaunchFee(address token) external payable {
        if (msg.sender != factory) revert NotAuthorized();
        if (msg.value == 0) return;
        launchFeePaid[token] += msg.value;
        address to = platform;
        emit LaunchFeePaid(token, to, msg.value);
        (bool ok,) = to.call{value: msg.value}("");
        if (!ok) revert LaunchFeeFailed();
    }

    // ---------------------------------------------------------------------
    // Direct payouts
    // ---------------------------------------------------------------------

    /// @notice Pays the caller its whole balance on `token`: the creator of a Creator, Repo, Fork or Crosschain coin, or
    ///         a team wallet. Pays no one else, so no other wallet's behaviour can hold a claim up.
    function claimCreator(address token) external nonReentrant returns (uint256 amount) {
        amount = claimable(token, msg.sender);
        _claim(token, amount, msg.sender);
    }

    /// @notice Like `claimCreator`, but pays only `amount` of the caller's balance, to `to`, and leaves the rest owed.
    function claimCreatorAmount(address token, uint256 amount, address to) external nonReentrant {
        _claim(token, amount, to);
    }

    /// @notice Pays the creator fees the caller earned on `token` before a takeover replaced it, to `to`.
    function claimLegacy(address token, address to) external nonReentrant returns (uint256 amount) {
        if (to == address(0)) revert ZeroAddress();
        amount = legacyOwed[token][msg.sender];
        if (amount == 0) revert NothingToClaim();
        Currency currency = quoteOf[token];
        legacyOwed[token][msg.sender] = 0;
        legacyTotal[token] -= amount;
        directPaid[token] += amount;
        totalOwed[currency] -= amount;
        emit Paid(token, Role.Legacy, to, amount);
        _pay1(currency, to, amount);
    }

    /// @notice Pays a Treasury or Cause coin's whole balance to its wallet, fixed at launch. Anyone may call: the caller
    ///         chooses nothing.
    function payBeneficiary(address token) external nonReentrant returns (uint256 amount) {
        LaunchType launchType = _coins[token].launchType;
        if (launchType != LaunchType.Treasury && launchType != LaunchType.Cause) revert WrongLaunchType();
        amount = coinOwed[token];
        if (amount == 0) revert NothingToClaim();
        address to = beneficiaryOf[token];
        Currency currency = quoteOf[token];
        coinOwed[token] = 0;
        directPaid[token] += amount;
        totalOwed[currency] -= amount;
        emit Paid(token, Role(uint8(launchType)), to, amount);
        _pay1(currency, to, amount);
    }

    /// @notice Pays the caller the cashback the distributor credited it on `token`.
    function claimCashback(address token) external nonReentrant returns (uint256 amount) {
        amount = cashbackOf[token][msg.sender];
        if (amount == 0) revert NothingToClaim();
        Currency currency = quoteOf[token];
        cashbackOf[token][msg.sender] = 0;
        cashbackTotal[token] -= amount;
        totalOwed[currency] -= amount;
        emit Paid(token, Role.Cashback, msg.sender, amount);
        _pay1(currency, msg.sender, amount);
    }

    // ---------------------------------------------------------------------
    // Pots (distributor only, each call carrying `potNonce(token)`)
    // ---------------------------------------------------------------------

    /// @notice Pays a pot out to the given wallets, in its quote. The distributor works out who and how much off chain;
    ///         the type caps how many wallets one payout may pay: Top10 at most 10, Jackpot exactly one, Holders, Repo
    ///         and Bagwork any number. Other types have no payout pot.
    /// @dev The escrow may call it too: for the distributor's payouts addressed to accounts, and, alone, for a Person
    ///      pot (which goes only to its account's escrow balance) and a Crosschain pot (which leaves only through the
    ///      escrow's bridge release). The distributor itself is refused on those two types.
    function withdrawPot(address token, address[] calldata to, uint256[] calldata amounts, uint256 nonce)
        external
        nonReentrant
        returns (uint256 total)
    {
        LaunchType launchType = _coins[token].launchType;
        Role role = Role(uint8(launchType));
        uint256 maxTo;
        if (launchType == LaunchType.Holders || launchType == LaunchType.Repo || launchType == LaunchType.Bagwork) {
            maxTo = type(uint256).max;
        } else if (launchType == LaunchType.Top10) {
            maxTo = C.TOP_HOLDERS;
        } else if (launchType == LaunchType.Jackpot) {
            maxTo = 1;
        } else if (launchType == LaunchType.Person || launchType == LaunchType.Crosschain) {
            if (msg.sender != escrow) revert WrongLaunchType();
            maxTo = 1;
            if (launchType == LaunchType.Crosschain) role = Role.Crosschain;
        } else {
            revert WrongLaunchType();
        }
        if (msg.sender != distributor && msg.sender != escrow) revert NotDistributor();
        if (to.length != amounts.length) revert LengthMismatch();
        if (to.length > maxTo) revert TooManyRecipients();
        if (nonce != potNonce[token]) revert StaleNonce();
        Currency currency = quoteOf[token];
        Payout[] memory payouts = new Payout[](to.length);
        for (uint256 i; i < to.length; ++i) {
            if (to[i] == address(0)) revert ZeroAddress();
            payouts[i] = Payout(currency, to[i], amounts[i]);
            total += amounts[i];
            emit Paid(token, role, to[i], amounts[i]);
        }
        if (total == 0) revert NothingToClaim();
        _spendPot(token, currency, total, nonce);
        _run(payouts);
    }

    /// @notice Moves part of a Cashback coin's pot to traders' own balances, which each trader claims with
    ///         `claimCashback`. Credited cashback belongs to the trader: nobody can take it back.
    function creditCashback(address token, address[] calldata traders, uint256[] calldata amounts, uint256 nonce)
        external
        nonReentrant
        onlyDistributor
        returns (uint256 total)
    {
        if (_coins[token].launchType != LaunchType.Cashback) revert WrongLaunchType();
        if (traders.length != amounts.length) revert LengthMismatch();
        if (nonce != potNonce[token]) revert StaleNonce();
        for (uint256 i; i < traders.length; ++i) {
            if (traders[i] == address(0)) revert ZeroAddress();
            cashbackOf[token][traders[i]] += amounts[i];
            total += amounts[i];
            emit CashbackCredited(token, traders[i], nonce, amounts[i]);
        }
        if (total == 0) revert NothingToClaim();
        uint256 owed = coinOwed[token];
        if (total > owed) revert AmountTooHigh();
        potNonce[token] = nonce + 1;
        coinOwed[token] = owed - total;
        potPaid[token] += total;
        cashbackTotal[token] += total;
    }

    /// @notice Spends `amount` of a pot buying a coin from its pool and burns every token bought: `totalSupply` goes
    ///         down by `tokensBurned`. Buyback and Liquidity (before graduation) buy the coin itself, Fork buys its
    ///         parent coin. The buy is a normal trade: it pays the bought coin's tier, whose coin part goes by that
    ///         coin's type (back to this pot on Buyback and Liquidity).
    /// @dev Spends claims, so no funds leave the settlement contract except to the pool. Reverts change nothing, so
    ///      the bot can retry any failure.
    /// @param minTokensOut The least the buy may return: the bot's own quote less its slippage. Must not be 0.
    /// @param deadline Last timestamp the buyback may run at, so a stuck transaction cannot run at a stale price.
    /// @param nonce `potNonce(token)` as the bot read it.
    function buyback(address token, uint256 amount, uint256 minTokensOut, uint256 deadline, uint256 nonce)
        external
        nonReentrant
        onlyDistributor
        returns (uint256 tokensBurned)
    {
        (LaunchType launchType, address target) = _buybackTarget(token);
        if (block.timestamp > deadline) revert Expired();
        if (amount == 0 || minTokensOut == 0) revert ZeroAmount();
        if (nonce != potNonce[token]) revert StaleNonce();
        // In the sniper window the buy would pay up to 90% of the pot as tax.
        if (block.timestamp < IHookView(hook).sniperWindowEnd(target)) revert SniperWindowOpen();
        tokensBurned = _buyAndBurn(token, target, amount, nonce);
        if (tokensBurned < minTokensOut) revert Slippage();
        emit Paid(token, Role(uint8(launchType)), address(0), amount);
        if (launchType == LaunchType.Fork) {
            emit ParentBurned(token, target, nonce, amount, tokensBurned, coinOwed[token]);
        } else {
            emit BuybackBurned(token, nonce, amount, tokensBurned, coinOwed[token]);
        }
    }

    /// @dev The coin a pot's buyback buys: the coin itself (Buyback; Liquidity before graduation) or the parent (Fork).
    function _buybackTarget(address token) internal view returns (LaunchType launchType, address target) {
        launchType = _coins[token].launchType;
        target = token;
        if (launchType == LaunchType.Fork) {
            target = beneficiaryOf[token];
        } else if (launchType == LaunchType.Liquidity) {
            if (IHookView(hook).graduated(token)) revert AlreadyGraduated();
        } else if (launchType != LaunchType.Buyback) {
            revert WrongLaunchType();
        }
    }

    /// @dev Takes `amount` from the pot, buys `target` with it and burns every token bought. The token's own burn:
    ///      supply really falls, with no dead-address balance for anyone to count or trust.
    function _buyAndBurn(address token, address target, uint256 amount, uint256 nonce)
        internal
        returns (uint256 tokensBurned)
    {
        Currency currency = quoteOf[token];
        _spendPot(token, currency, amount, nonce);
        tokensBurned = abi.decode(_lockRaw(abi.encode(OP_BUY, abi.encode(target, currency, amount))), (uint256));
        ERC20Burnable(target).burn(tokensBurned);
    }

    /// @notice Adds up to `amount` of a graduated Liquidity coin's pot to its pool, as liquidity the locker owns
    ///         forever: a quote-only position from just above the current price up to the launch price, which sellers
    ///         trade against. What the position could not take (rounding) stays in the pot.
    function addLiquidity(address token, uint256 amount, uint256 nonce)
        external
        nonReentrant
        onlyDistributor
        returns (uint128 liquidity, uint256 used)
    {
        if (_coins[token].launchType != LaunchType.Liquidity) revert WrongLaunchType();
        if (!IHookView(hook).graduated(token)) revert NotGraduated();
        if (amount == 0) revert ZeroAmount();
        if (nonce != potNonce[token]) revert StaleNonce();
        Currency currency = quoteOf[token];
        _spendPot(token, currency, amount, nonce);
        (liquidity, used) =
            abi.decode(_lockRaw(abi.encode(OP_LIQUIDITY, abi.encode(token, currency, amount))), (uint128, uint256));
        uint256 back = amount - used;
        if (back != 0) {
            coinOwed[token] += back;
            potPaid[token] -= back;
            totalOwed[currency] += back;
        }
        emit Paid(token, Role.Liquidity, address(0), used);
        emit LiquidityAdded(token, nonce, used, liquidity, coinOwed[token]);
    }

    /// @notice Pays each token's platform share to `platform`, in the token's quote currency. Anyone may call; the
    ///         caller chooses nothing but the list. Tokens with nothing owed are skipped. Consecutive tokens with the
    ///         same quote are paid out together, so callers should group them.
    /// @return total Sum of the payouts (raw units; mixes currencies if the tokens do).
    function sweep(address[] calldata tokens) external nonReentrant returns (uint256 total) {
        return _sweep(tokens, platformOwed, platformPaid, Role.Platform, platform);
    }

    /// @notice Pays each token's hot-wallet share to `hot`, exactly as `sweep` pays the platform's. Anyone may call.
    ///         Separate from `sweep` so neither wallet can hold the other's payout up.
    function sweepHot(address[] calldata tokens) external nonReentrant returns (uint256 total) {
        return _sweep(tokens, hotOwed, hotPaid, Role.Hot, hot);
    }

    function _sweep(
        address[] calldata tokens,
        mapping(address => uint256) storage owed,
        mapping(address => uint256) storage paid,
        Role role,
        address wallet
    ) internal returns (uint256 total) {
        Payout[] memory payouts = new Payout[](tokens.length);
        uint256 n;
        for (uint256 i; i < tokens.length; ++i) {
            address token = tokens[i];
            uint256 p = owed[token];
            if (p == 0) continue;
            owed[token] = 0;
            paid[token] += p;
            emit Paid(token, role, wallet, p);
            Currency currency = quoteOf[token];
            totalOwed[currency] -= p;
            total += p;
            if (n != 0 && payouts[n - 1].currency == currency) payouts[n - 1].amount += p;
            else payouts[n++] = Payout(currency, wallet, p);
        }
        if (n == 0) return 0;
        assembly ("memory-safe") {
            mstore(payouts, n)
        }
        _run(payouts);
    }

    /// @notice Sends anything the vault holds beyond what it owes to the platform wallet: claims on `currency` that
    ///         someone minted or transferred to it, and any native coin forced in with selfdestruct. Anyone may call.
    ///         Owed balances are never touched.
    function skim(Currency currency) external nonReentrant returns (uint256 claims, uint256 native) {
        uint256 held = _claimOf(address(this), currency);
        uint256 owed = totalOwed[currency];
        claims = held > owed ? held - owed : 0;
        native = address(this).balance;
        if (claims == 0 && native == 0) return (0, 0);
        address to = platform;
        emit Skimmed(to, currency, claims, native);
        if (claims != 0) _pay1(currency, to, claims);
        if (native != 0) {
            (bool ok,) = to.call{value: native}("");
            if (!ok) revert SkimFailed();
        }
    }

    // ---------------------------------------------------------------------
    // Team
    // ---------------------------------------------------------------------

    /// @notice A Team coin's wallets and their bps (empty for other launch types).
    function team(address token) external view returns (address[] memory wallets, uint16[] memory bps) {
        uint256[] storage shares = _team[token];
        wallets = new address[](shares.length);
        bps = new uint16[](shares.length);
        for (uint256 i; i < shares.length; ++i) {
            wallets[i] = address(uint160(shares[i] >> 16));
            bps[i] = uint16(shares[i]);
        }
    }

    /// @notice What `wallet` is owed directly on `token` now: the creator's balance on Creator, its half on Repo and
    ///         Fork, or the whole unreleased pot on Crosschain (the creator may claim it here instead of bridging); a team wallet's unpaid earnings on Team; the wallet's balance on Treasury and Cause (paid by
    ///         `payBeneficiary`); a trader's credited balance on Cashback. Otherwise nothing.
    function claimable(address token, address wallet) public view returns (uint256) {
        Coin memory c = _coins[token];
        LaunchType t = c.launchType;
        if (t == LaunchType.Creator || t == LaunchType.Crosschain) return wallet == c.creator ? coinOwed[token] : 0;
        if (t == LaunchType.Repo || t == LaunchType.Fork) return wallet == c.creator ? creatorOwed[token] : 0;
        if (t == LaunchType.Team) return _earned(token, wallet) - memberPaid[token][wallet];
        if (t == LaunchType.Treasury || t == LaunchType.Cause) {
            return wallet == beneficiaryOf[token] ? coinOwed[token] : 0;
        }
        if (t == LaunchType.Cashback) return cashbackOf[token][wallet];
        return 0;
    }

    /// @dev A team wallet's lifetime earnings: its bps of `teamAccrued`, rounded down; wallet 0 takes what the
    ///      rounding leaves, so the wallets' earnings always sum to `teamAccrued`.
    function _earned(address token, address wallet) internal view returns (uint256 earned) {
        uint256[] storage shares = _team[token];
        uint256 n = shares.length;
        uint256 accrued = teamAccrued[token];
        uint256 others;
        bool first;
        for (uint256 i; i < n; ++i) {
            uint256 s = shares[i];
            address w = address(uint160(s >> 16));
            if (i == 0) {
                first = w == wallet;
                continue;
            }
            uint256 share = accrued * uint16(s) / C.BPS;
            others += share;
            if (w == wallet) return share;
        }
        return first ? accrued - others : 0;
    }

    function _isTeamWallet(address token, address wallet) internal view returns (bool) {
        uint256[] storage shares = _team[token];
        for (uint256 i; i < shares.length; ++i) {
            if (address(uint160(shares[i] >> 16)) == wallet) return true;
        }
        return false;
    }

    // ---------------------------------------------------------------------
    // Creator hand-off (two-step)
    // ---------------------------------------------------------------------

    /// @notice Offers the creator role for `token` to `to`. Offering address(0) cancels.
    /// @dev Callable by the current creator only. The creator's unclaimed balance moves with the role. Does not
    ///      touch an open takeover proposal.
    function offerCreator(address token, address to) external onlyCreator(token) {
        pendingCreator[token] = to;
        emit CreatorOffered(token, msg.sender, to);
    }

    /// @notice Accepts a pending creator offer.
    /// @dev Callable by the offered address only. An open takeover proposal for the same address is settled by
    ///      the hand-off, so it is cleared.
    function acceptCreator(address token) external {
        address pending = pendingCreator[token];
        if (pending == address(0) || msg.sender != pending) revert NotPendingCreator();
        _coins[token].creator = pending;
        delete pendingCreator[token];
        emit CreatorAccepted(token, pending);
        if (reassignment[token].to == pending) {
            delete reassignment[token];
            emit ReassignCancelled(token, pending, pending);
        }
    }

    // ---------------------------------------------------------------------
    // Roles and takeovers (creator manager, with notice)
    // ---------------------------------------------------------------------

    /// @notice Rotates the platform wallet. Factory admin only. Takes effect on the next sweep; the platform share is
    ///         the only money it can redirect.
    function setPlatform(address platform_) external onlyFactoryAdmin {
        if (platform_ == address(0)) revert ZeroAddress();
        platform = platform_;
        emit PlatformSet(platform_);
    }

    /// @notice Rotates the hot wallet. Factory admin only. Takes effect on the next `sweepHot`; the hot wallet's share
    ///         is the only money it can redirect.
    function setHot(address hot_) external onlyFactoryAdmin {
        if (hot_ == address(0)) revert ZeroAddress();
        hot = hot_;
        emit HotSet(hot_);
    }

    /// @notice Replaces the creator manager. Factory admin only. Every open proposal the previous manager made
    ///         becomes void (it can no longer be accepted), so a stolen manager key is neutralised in one call.
    function setCreatorManager(address manager) external onlyFactoryAdmin {
        if (manager == address(0)) revert ZeroAddress();
        emit CreatorManagerSet(creatorManager, manager);
        creatorManager = manager;
        ++managerEpoch;
    }

    /// @notice Replaces the distributor. Factory admin only.
    function setDistributor(address distributor_) external onlyFactoryAdmin {
        if (distributor_ == address(0)) revert ZeroAddress();
        emit DistributorSet(distributor, distributor_);
        distributor = distributor_;
    }

    /// @notice Proposes `to` as `token`'s new creator. `to` can accept once `reassignNotice` has passed, for
    ///         `REASSIGN_WINDOW`. A new proposal replaces an open one and restarts the notice.
    /// @dev Callable by the creator manager only.
    function proposeReassign(address token, address to) external {
        if (msg.sender != creatorManager) revert NotCreatorManager();
        address current = _coins[token].creator;
        if (current == address(0)) revert UnknownToken();
        if (to == address(0) || to == current) revert InvalidReassign();
        uint256 eta = block.timestamp + reassignNotice;
        reassignment[token] = Reassignment(to, uint64(eta), managerEpoch);
        emit ReassignProposed(token, current, to, eta);
    }

    /// @notice Cancels `token`'s open takeover proposal. Callable by the factory admin or the creator manager.
    function cancelReassign(address token) external {
        if (msg.sender != IFactoryAdmin(factory).admin() && msg.sender != creatorManager) revert NotAdminOrManager();
        address to = reassignment[token].to;
        if (to == address(0)) revert NoReassign();
        delete reassignment[token];
        emit ReassignCancelled(token, to, msg.sender);
    }

    /// @notice Accepts a takeover proposal once its notice has passed. The replaced creator keeps what it had
    ///         earned (`legacyOwed`, claimable with `claimLegacy`).
    /// @dev Callable by the proposed address only. Clears any pending voluntary offer (emitting a cancelled offer).
    function acceptReassign(address token) external {
        Reassignment memory r = reassignment[token];
        if (r.to == address(0) || msg.sender != r.to) revert NoReassign();
        if (r.epoch != managerEpoch) revert StaleReassign();
        if (block.timestamp < r.eta) revert NoticeRunning();
        if (block.timestamp > uint256(r.eta) + REASSIGN_WINDOW) revert ReassignExpired();
        Coin storage coin = _coins[token];
        address from = coin.creator;
        LaunchType t = coin.launchType;
        uint256 backlog;
        if (t == LaunchType.Creator) {
            backlog = coinOwed[token];
            coinOwed[token] = 0;
        } else if (t == LaunchType.Repo || t == LaunchType.Fork) {
            backlog = creatorOwed[token];
            creatorOwed[token] = 0;
        }
        if (backlog != 0) {
            legacyOwed[token][from] += backlog;
            legacyTotal[token] += backlog;
        }
        coin.creator = r.to;
        if (pendingCreator[token] != address(0)) {
            delete pendingCreator[token];
            emit CreatorOffered(token, from, address(0));
        }
        delete reassignment[token];
        emit CreatorReassigned(token, from, r.to, backlog);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function creatorOf(address token) external view returns (address) {
        return _coins[token].creator;
    }

    function launchTypeOf(address token) external view returns (LaunchType) {
        return _coins[token].launchType;
    }

    /// @notice A token's pot: its type (the pot's tag), what is in it, what has left it, and the nonce the next pot
    ///         call must carry. On direct types `owed` is the direct balance and nothing ever leaves through a pot.
    function potOf(address token)
        external
        view
        returns (LaunchType launchType, uint256 owed, uint256 paid, uint256 nonce)
    {
        return (_coins[token].launchType, coinOwed[token], potPaid[token], potNonce[token]);
    }

    /// @notice Unpaid and lifetime-paid amounts for the main roles of `token`, in its quote currency.
    function balances(address token)
        external
        view
        returns (
            uint256 coinUnpaid,
            uint256 creatorUnpaid,
            uint256 platformUnpaid,
            uint256 directPaidOut,
            uint256 potPaidOut,
            uint256 platformPaidOut
        )
    {
        return (
            coinOwed[token],
            creatorOwed[token],
            platformOwed[token],
            directPaid[token],
            potPaid[token],
            platformPaid[token]
        );
    }

    /// @notice Everything `token` still owes, every role and pot.
    function tokenOwed(address token) external view returns (uint256) {
        return coinOwed[token] + creatorOwed[token] + platformOwed[token] + hotOwed[token] + legacyTotal[token]
            + cashbackTotal[token];
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    /// @dev Pays `amount` of the caller's balance on `token` to `to`.
    function _claim(address token, uint256 amount, address to) internal {
        Coin memory c = _coins[token];
        LaunchType t = c.launchType;
        bool isTeam = t == LaunchType.Team;
        if (isTeam) {
            if (!_isTeamWallet(token, msg.sender)) revert NotCreator();
        } else if (
            (t != LaunchType.Creator && t != LaunchType.Repo && t != LaunchType.Fork && t != LaunchType.Crosschain)
                || msg.sender != c.creator
        ) {
            revert NotCreator();
        }
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert NothingToClaim();
        if (amount > claimable(token, msg.sender)) revert AmountTooHigh();
        Currency currency = quoteOf[token];
        if (isTeam) memberPaid[token][msg.sender] += amount;
        if (t == LaunchType.Repo || t == LaunchType.Fork) creatorOwed[token] -= amount;
        else coinOwed[token] -= amount;
        directPaid[token] += amount;
        totalOwed[currency] -= amount;
        emit Paid(token, isTeam ? Role.Team : Role.Creator, to, amount);
        _pay1(currency, to, amount);
    }

    /// @dev Takes `amount` out of `token`'s pot for a pot call carrying `nonce` (already checked).
    function _spendPot(address token, Currency currency, uint256 amount, uint256 nonce) internal {
        uint256 owed = coinOwed[token];
        if (amount > owed) revert AmountTooHigh();
        potNonce[token] = nonce + 1;
        coinOwed[token] = owed - amount;
        potPaid[token] += amount;
        totalOwed[currency] -= amount;
    }

    function _pay1(Currency currency, address to, uint256 amount) internal {
        Payout[] memory p = new Payout[](1);
        p[0] = Payout(currency, to, amount);
        _run(p);
    }

    // ---------------------------------------------------------------------
    // Settlement
    // ---------------------------------------------------------------------

    /// @dev Pays inside a lock: directly if someone already holds the settlement lock (this contract's deltas still
    ///      net to zero before it returns), otherwise through a lock of its own.
    function _run(Payout[] memory payouts) internal {
        if (_isLocked()) _pay(payouts);
        else _lockRaw(abi.encode(OP_PAY, abi.encode(payouts)));
    }

    function _onLock(bytes calldata data) internal override returns (bytes memory) {
        (uint8 op, bytes memory payload) = abi.decode(data, (uint8, bytes));
        if (op == OP_BUY) {
            (address token, Currency currency, uint256 amount) = abi.decode(payload, (address, Currency, uint256));
            return abi.encode(_buy(token, currency, amount));
        }
        if (op == OP_LIQUIDITY) {
            (address token, Currency currency, uint256 amount) = abi.decode(payload, (address, Currency, uint256));
            address locker = IHookView(hook).locker();
            // The locker settles the position with this claim and hands back what the position did not take.
            _transferClaim(locker, currency, amount);
            (uint128 liquidity, uint256 used) = ILockerLiquidity(locker).addPotLiquidity(token, amount);
            return abi.encode(liquidity, used);
        }
        _pay(abi.decode(payload, (Payout[])));
        return "";
    }

    /// @dev The buyback's swap: exact-input buy, paid by burning this vault's claim on the quote. The tokens come here
    ///      for `buyback` to burn. The hook's fee is a claim back to this vault and a `credit` like any other swap's.
    function _buy(address token, Currency currency, uint256 amount) internal returns (uint256 tokensOut) {
        BalanceDelta delta = poolManager.swap(
            Dex.key(currency, token, hook, address(poolManager), C.POOL_FEE, C.TICK_SPACING),
            IDexManager.SwapParams({
                zeroForOne: true,
                amountSpecified: -int256(amount),
                sqrtPriceLimitX96: Dex.MIN_SQRT_PRICE + 1
            }),
            ""
        );
        tokensOut = uint256(uint128(delta.amount1()));
        _burnClaim(address(this), currency, amount);
        _take(Currency.wrap(token), address(this), tokensOut);
    }

    /// @dev For each payout: burns that much of this vault's claim and takes the currency to the recipient.
    function _pay(Payout[] memory payouts) internal {
        for (uint256 i; i < payouts.length; ++i) {
            Payout memory p = payouts[i];
            if (p.amount == 0) continue;
            _burnClaim(address(this), p.currency, p.amount);
            _take(p.currency, p.to, p.amount);
        }
    }
}
