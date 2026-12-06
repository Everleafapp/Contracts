// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Currency} from "@dex/Dex.sol";
import {ILeafFeeVault, ILeafFactoryView, LaunchType} from "./interfaces/ILeafLaunchpad.sol";

/// @title LeafEscrow
/// @notice Two jobs the fee vault hands off, both for money that is owed to something other than a wallet on this
///         chain.
///
///         1. Account balances. Fees owed to a named account (an X or GitHub account, known on chain only as a
///            32-byte hash the server computes from the provider and the provider's user id) wait here, one balance
///            per account and currency across every coin, until the account's owner signs in and the attester links
///            the account to a wallet. From then on that wallet claims the balance directly. Money gets here two ways:
///            `settlePerson`, which anyone may call and which moves a Person coin's whole pot to the account fixed at
///            its launch (nobody chooses anything), and `creditAccounts`, the distributor's pot payout addressed to
///            accounts instead of wallets (Repo contributors, Bagwork winners).
///
///         2. Cross-chain pots. A Crosschain coin's pot is released by the distributor only into a call on a bridge
///            target the factory admin has listed, with the coin's destination (fixed at launch, stored in the
///            factory) in the event. The coin's creator can claim the pot from the vault on this chain instead.
///
/// @dev Holds real currency (the native coin, ERC-20 quotes), not settlement claims: the vault pays it like any
///      wallet. `totalHeld[currency]` is the sum of every account balance in that currency and never exceeds what the
///      contract holds; anything above it (a stray transfer) can be skimmed to the platform wallet.
///
///      Trust, in one place (the full model is in docs/SPEC.md):
///        - The attester can link an account that has no live link. A new link only becomes usable `linkDelay` after
///          it is made; until then the admin or the attester can cancel it, and replacing the attester with
///          `voidPending` voids every link the old one made that had not yet matured. It can never change or remove a
///          link that is live.
///        - A linked wallet moves its own link at once. The admin can propose a different wallet for a linked
///          account; it takes effect only after `RELINK_DELAY`, the linked wallet can cancel it at any time, and it
///          can claim everything in the meantime.
///        - The distributor chooses which accounts a Repo or Bagwork payout credits, exactly as it chooses wallets in
///          the vault's `withdrawPot`. It has no say over a Person pot, and it cannot send a Crosschain pot anywhere
///          but into a listed bridge call.
contract LeafEscrow is ReentrancyGuardTransient {
    using SafeERC20 for IERC20;

    /// @dev One slot. `activeAt` is when the wallet may first claim; `epoch` the attester epoch the link was made in.
    struct Link {
        address wallet;
        uint64 activeAt;
        uint32 epoch;
    }

    struct Relink {
        address to;
        uint64 eta;
    }

    /// @notice The longest link delay a deployment can use.
    uint256 public constant MAX_LINK_DELAY = 7 days;
    /// @notice How long an admin's proposal to move a linked account to another wallet waits before it can take effect.
    uint256 public constant RELINK_DELAY = 7 days;
    /// @notice How long such a proposal stays executable once its delay has run out.
    uint256 public constant RELINK_WINDOW = 7 days;

    /// @notice LeafFeeVault: where the pots are.
    ILeafFeeVault public immutable vault;
    /// @notice LeafFactory: its admin governs this contract, and it holds each Crosschain coin's destination.
    ILeafFactoryView public immutable factory;
    /// @notice How long a new link waits before its wallet can claim (24 hours on mainnet).
    uint256 public immutable linkDelay;

    /// @notice Links accounts to wallets. Set by the factory admin.
    address public attester;
    /// @notice Bumped when the admin replaces the attester and voids its pending links.
    uint32 public attesterEpoch;
    /// @notice When each past attester epoch ended. A link from a past epoch counts only if it had matured by then.
    mapping(uint32 epoch => uint64) public epochEndedAt;

    mapping(bytes32 account => Link) internal _links;
    /// @notice The admin's open proposal to move a linked account to another wallet, if any.
    mapping(bytes32 account => Relink) public relinkOf;

    /// @notice What waits for an account, per currency (address 0 = the native coin), across every coin.
    mapping(bytes32 account => mapping(Currency currency => uint256)) public accountBalance;
    /// @notice What an account has been paid so far, per currency.
    mapping(bytes32 account => mapping(Currency currency => uint256)) public accountPaid;
    /// @notice Sum of every account balance in `currency`. Never more than this contract holds.
    mapping(Currency currency => uint256) public totalHeld;

    /// @notice The bridge calls a Crosschain pot may be released into: a target contract, one of its functions, and
    ///         the exact length of that call's calldata in bytes (0 = not listed).
    mapping(address target => mapping(bytes4 selector => uint256 dataLength)) public bridgeCallLength;

    event AttesterSet(address indexed previous, address indexed current, bool pendingVoided, uint32 epoch);
    /// @notice `account` was linked to `wallet`, which can claim from `activeAt`. `by` is the attester, the previous
    ///         wallet (a move) or the caller that executed an admin relink.
    event AccountLinked(bytes32 indexed account, address indexed wallet, uint256 activeAt, address indexed by);
    event AccountLinkCancelled(bytes32 indexed account, address indexed wallet, address indexed by);
    event RelinkProposed(bytes32 indexed account, address indexed from, address indexed to, uint256 eta);
    event RelinkCancelled(bytes32 indexed account, address indexed to, address indexed by);
    /// @notice `amount` of `currency` from `token`'s pot now waits for `account`. `nonce` is the pot nonce it used.
    event AccountCredited(
        bytes32 indexed account, address indexed token, Currency indexed currency, uint256 amount, uint256 nonce
    );
    event AccountPaid(bytes32 indexed account, Currency indexed currency, address indexed to, uint256 amount);
    event BridgeCallSet(address indexed target, bytes4 indexed selector, uint256 dataLength);
    /// @notice `amount` of the native coin left `token`'s pot into `target` with `data`, for the coin's destination
    ///         (`destChainId`, `destRecipient`, as fixed at launch). `data` carries the bridge's order id.
    event CrosschainReleased(
        address indexed token,
        uint256 indexed nonce,
        uint256 amount,
        uint256 destChainId,
        bytes destRecipient,
        address indexed target,
        bytes data
    );
    event Skimmed(address indexed to, Currency indexed currency, uint256 amount);

    error ZeroAddress();
    error ZeroAccount();
    error InvalidDelay();
    error NotAuthorized();
    error NotAttester();
    error NotDistributor();
    error NotLinkedWallet();
    error AlreadyLinked();
    error NotPending();
    error NotLinked();
    error InvalidRelink();
    error NoRelink();
    error DelayRunning();
    error RelinkExpired();
    error WrongLaunchType();
    error LengthMismatch();
    error NothingToClaim();
    error TransferMismatch();
    error PayFailed();
    error BridgeCallNotAllowed();
    error BridgeCallFailed();
    error NotNative();
    error NotAContract();

    modifier onlyAdmin() {
        if (msg.sender != factory.admin()) revert NotAuthorized();
        _;
    }

    modifier onlyDistributor() {
        if (msg.sender != vault.distributor()) revert NotDistributor();
        _;
    }

    /// @param vault_ LeafFeeVault.
    /// @param factory_ LeafFactory.
    /// @param attester_ First attester.
    /// @param linkDelay_ Seconds a new link waits before its wallet can claim, 1 second to 7 days.
    /// @param bridgeTarget_ A first bridge call to list (the chain's bridge depository), or zero for none.
    /// @param bridgeSelector_ Its function selector.
    /// @param bridgeDataLength_ Its calldata length in bytes.
    constructor(
        address vault_,
        address factory_,
        address attester_,
        uint256 linkDelay_,
        address bridgeTarget_,
        bytes4 bridgeSelector_,
        uint256 bridgeDataLength_
    ) {
        if (vault_ == address(0) || factory_ == address(0) || attester_ == address(0)) revert ZeroAddress();
        if (linkDelay_ == 0 || linkDelay_ > MAX_LINK_DELAY) revert InvalidDelay();
        vault = ILeafFeeVault(vault_);
        factory = ILeafFactoryView(factory_);
        linkDelay = linkDelay_;
        attester = attester_;
        emit AttesterSet(address(0), attester_, false, 0);
        if (bridgeTarget_ != address(0)) _setBridgeCall(bridgeTarget_, bridgeSelector_, bridgeDataLength_);
    }

    /// @dev The vault's payouts in the native coin arrive here from the DEX's settlement contract.
    receive() external payable {}

    // ---------------------------------------------------------------------
    // Money in
    // ---------------------------------------------------------------------

    /// @notice Moves a Person coin's whole pot to the escrow balance of the account fixed at its launch. Anyone may
    ///         call: the caller chooses nothing.
    function settlePerson(address token) external nonReentrant returns (uint256 amount) {
        if (vault.launchTypeOf(token) != LaunchType.Person) revert WrongLaunchType();
        amount = vault.coinOwed(token);
        if (amount == 0) revert NothingToClaim();
        uint256 nonce = vault.potNonce(token);
        Currency currency = _pull(token, amount, nonce);
        _credit(vault.refOf(token), token, currency, amount, nonce);
    }

    /// @notice Pays part of a payout pot (Holders, Top10, Repo, Bagwork, Jackpot) to accounts instead of wallets: each
    ///         amount waits here for its account. Distributor only, carrying the vault's `potNonce(token)`.
    /// @dev A Person pot has one fixed account (`settlePerson`) and a Crosschain pot one fixed destination
    ///      (`releaseCrosschain`), so both are refused here.
    function creditAccounts(address token, bytes32[] calldata accounts, uint256[] calldata amounts, uint256 nonce)
        external
        nonReentrant
        onlyDistributor
        returns (uint256 total)
    {
        LaunchType t = vault.launchTypeOf(token);
        if (t == LaunchType.Person || t == LaunchType.Crosschain) revert WrongLaunchType();
        if (accounts.length != amounts.length) revert LengthMismatch();
        for (uint256 i; i < amounts.length; ++i) {
            total += amounts[i];
        }
        if (total == 0) revert NothingToClaim();
        Currency currency = _pull(token, total, nonce);
        for (uint256 i; i < accounts.length; ++i) {
            if (amounts[i] != 0) _credit(accounts[i], token, currency, amounts[i], nonce);
        }
    }

    // ---------------------------------------------------------------------
    // Money out
    // ---------------------------------------------------------------------

    /// @notice Pays the whole balance of `account` in `currency` to `to`. Callable by the account's linked wallet only,
    ///         once its link is live.
    function claimAccount(bytes32 account, Currency currency, address to) external nonReentrant returns (uint256) {
        address wallet = _liveWallet(account);
        if (wallet == address(0) || msg.sender != wallet) revert NotLinkedWallet();
        if (to == address(0)) revert ZeroAddress();
        return _payAccount(account, currency, to);
    }

    /// @notice Pays the whole balance of `account` in `currency` to its linked wallet. Anyone may call (the ops bot does,
    ///         so a linked account's new fees reach it without waiting): the caller chooses nothing.
    function payAccount(bytes32 account, Currency currency) external nonReentrant returns (uint256) {
        address wallet = _liveWallet(account);
        if (wallet == address(0)) revert NotLinked();
        return _payAccount(account, currency, wallet);
    }

    /// @notice Releases `amount` of a Crosschain coin's pot into a listed bridge call, which carries the whole amount
    ///         as value. Distributor only, carrying the vault's `potNonce(token)`; a revert changes nothing, so any
    ///         failure can be resent as it is, and a release that landed cannot run twice.
    /// @dev What is checked on chain: the coin's type, that its quote is the native coin, that `target`, the function
    ///      selector of `data` and the length of `data` are as the admin listed them, that the pot holds `amount`, the
    ///      nonce, and that exactly `amount` left this contract. What cannot be checked: that the bridge order named in `data` really
    ///      pays the coin's destination. The destination in the event is the one fixed at launch, so anyone can compare
    ///      it with the bridge's public record of the order in `data`.
    function releaseCrosschain(address token, uint256 amount, address target, bytes calldata data, uint256 nonce)
        external
        nonReentrant
        onlyDistributor
    {
        if (vault.launchTypeOf(token) != LaunchType.Crosschain) revert WrongLaunchType();
        if (amount == 0) revert NothingToClaim();
        if (data.length < 4 || bridgeCallLength[target][bytes4(data[:4])] != data.length) revert BridgeCallNotAllowed();
        uint256 before = address(this).balance;
        Currency currency = _pull(token, amount, nonce);
        if (Currency.unwrap(currency) != address(0)) revert NotNative();
        (uint256 destChainId, bytes memory destRecipient) = factory.destinationOf(token);
        emit CrosschainReleased(token, nonce, amount, destChainId, destRecipient, target, data);
        (bool ok,) = target.call{value: amount}(data);
        if (!ok) revert BridgeCallFailed();
        // The target took all of it and sent nothing back: a partial refund would sit here owned by nobody.
        if (address(this).balance != before) revert TransferMismatch();
    }

    /// @notice Sends anything this contract holds in `currency` beyond the account balances to the platform wallet.
    ///         Anyone may call. Account balances are never touched.
    function skim(Currency currency) external nonReentrant returns (uint256 amount) {
        uint256 held = _balance(currency);
        uint256 owed = totalHeld[currency];
        if (held <= owed) return 0;
        amount = held - owed;
        address to = vault.platform();
        emit Skimmed(to, currency, amount);
        _send(currency, to, amount);
    }

    // ---------------------------------------------------------------------
    // Links
    // ---------------------------------------------------------------------

    /// @notice Links `account` to `wallet`. Attester only, and only for an account with no pending or live link. The
    ///         wallet can claim once `linkDelay` has passed; until then the admin or the attester can cancel the link.
    function link(bytes32 account, address wallet) external {
        if (msg.sender != attester) revert NotAttester();
        if (account == bytes32(0)) revert ZeroAccount();
        if (wallet == address(0)) revert ZeroAddress();
        Link memory l = _links[account];
        if (l.wallet != address(0) && _counts(l)) revert AlreadyLinked();
        uint256 activeAt = block.timestamp + linkDelay;
        _links[account] = Link(wallet, uint64(activeAt), attesterEpoch);
        emit AccountLinked(account, wallet, activeAt, msg.sender);
    }

    /// @notice Cancels a link that has not matured yet. Callable by the factory admin or the attester.
    function cancelLink(bytes32 account) external {
        if (msg.sender != factory.admin() && msg.sender != attester) revert NotAuthorized();
        Link memory l = _links[account];
        if (l.wallet == address(0) || !_counts(l) || block.timestamp >= l.activeAt) revert NotPending();
        delete _links[account];
        emit AccountLinkCancelled(account, l.wallet, msg.sender);
    }

    /// @notice Moves the caller's account to another wallet, at once. Callable by the account's linked wallet only,
    ///         once its link is live. Clears any admin proposal for the account.
    function transferLink(bytes32 account, address to) external {
        address wallet = _liveWallet(account);
        if (wallet == address(0) || msg.sender != wallet) revert NotLinkedWallet();
        if (to == address(0)) revert ZeroAddress();
        _clearRelink(account, msg.sender);
        _links[account] = Link(to, uint64(block.timestamp), attesterEpoch);
        emit AccountLinked(account, to, block.timestamp, msg.sender);
    }

    /// @notice Proposes moving a linked account to `to` (a lost or compromised wallet). Factory admin only. It can be
    ///         executed after `RELINK_DELAY`, for `RELINK_WINDOW`; until then the linked wallet can cancel it and
    ///         claim everything it is owed. A new proposal replaces an open one and restarts the delay.
    function proposeRelink(bytes32 account, address to) external onlyAdmin {
        address wallet = _liveWallet(account);
        if (wallet == address(0)) revert NotLinked();
        if (to == address(0) || to == wallet) revert InvalidRelink();
        uint256 eta = block.timestamp + RELINK_DELAY;
        relinkOf[account] = Relink(to, uint64(eta));
        emit RelinkProposed(account, wallet, to, eta);
    }

    /// @notice Cancels an open relink proposal. Callable by the factory admin or the account's linked wallet.
    function cancelRelink(bytes32 account) external {
        address wallet = _liveWallet(account);
        if (msg.sender != factory.admin() && (wallet == address(0) || msg.sender != wallet)) revert NotAuthorized();
        if (relinkOf[account].to == address(0)) revert NoRelink();
        _clearRelink(account, msg.sender);
    }

    /// @notice Carries out a relink proposal whose delay has passed. Anyone may call: the caller chooses nothing.
    function executeRelink(bytes32 account) external {
        Relink memory r = relinkOf[account];
        if (r.to == address(0)) revert NoRelink();
        if (block.timestamp < r.eta) revert DelayRunning();
        if (block.timestamp > uint256(r.eta) + RELINK_WINDOW) revert RelinkExpired();
        delete relinkOf[account];
        _links[account] = Link(r.to, uint64(block.timestamp), attesterEpoch);
        emit AccountLinked(account, r.to, block.timestamp, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Admin
    // ---------------------------------------------------------------------

    /// @notice Replaces the attester. Factory admin only. With `voidPending`, every link the previous attester made
    ///         that has not matured yet stops counting, in this one call (a stolen attester key); without it, pending
    ///         links carry on (a routine rotation). Links that are already live are never affected.
    function setAttester(address attester_, bool voidPending) external onlyAdmin {
        if (attester_ == address(0)) revert ZeroAddress();
        uint32 epoch = attesterEpoch;
        if (voidPending) {
            epochEndedAt[epoch] = uint64(block.timestamp);
            attesterEpoch = ++epoch;
        }
        emit AttesterSet(attester, attester_, voidPending, epoch);
        attester = attester_;
    }

    /// @notice Lists a bridge call that Crosschain pots may be released into: a target contract, one function selector
    ///         and that call's exact calldata length (`dataLength` 0 delists it). Factory admin only.
    function setBridgeCall(address target, bytes4 selector, uint256 dataLength) external onlyAdmin {
        _setBridgeCall(target, selector, dataLength);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    /// @notice The wallet `account` is linked to and when it can (or could) first claim. `live` is false while the
    ///         link is still waiting out its delay. An account with no link, or whose pending link was voided, returns
    ///         zeros.
    function linkOf(bytes32 account) external view returns (address wallet, uint256 activeAt, bool live) {
        Link memory l = _links[account];
        if (l.wallet == address(0) || !_counts(l)) return (address(0), 0, false);
        return (l.wallet, l.activeAt, block.timestamp >= l.activeAt);
    }

    // ---------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------

    /// @dev A link counts unless it was made in a past attester epoch and had not matured when that epoch ended.
    function _counts(Link memory l) internal view returns (bool) {
        return l.epoch == attesterEpoch || l.activeAt <= epochEndedAt[l.epoch];
    }

    /// @dev The wallet that can claim for `account` now, or zero.
    function _liveWallet(bytes32 account) internal view returns (address) {
        Link memory l = _links[account];
        if (l.wallet == address(0) || !_counts(l) || block.timestamp < l.activeAt) return address(0);
        return l.wallet;
    }

    function _clearRelink(bytes32 account, address by) internal {
        address to = relinkOf[account].to;
        if (to == address(0)) return;
        delete relinkOf[account];
        emit RelinkCancelled(account, to, by);
    }

    function _setBridgeCall(address target, bytes4 selector, uint256 dataLength) internal {
        if (dataLength != 0 && (dataLength < 4 || target.code.length == 0)) revert NotAContract();
        bridgeCallLength[target][selector] = dataLength;
        emit BridgeCallSet(target, selector, dataLength);
    }

    /// @dev Takes `amount` of `token`'s pot from the vault into this contract and checks exactly that much arrived.
    function _pull(address token, uint256 amount, uint256 nonce) internal returns (Currency currency) {
        currency = vault.quoteOf(token);
        uint256 before = _balance(currency);
        address[] memory to = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        to[0] = address(this);
        amounts[0] = amount;
        vault.withdrawPot(token, to, amounts, nonce);
        if (_balance(currency) != before + amount) revert TransferMismatch();
    }

    function _credit(bytes32 account, address token, Currency currency, uint256 amount, uint256 nonce) internal {
        if (account == bytes32(0)) revert ZeroAccount();
        accountBalance[account][currency] += amount;
        totalHeld[currency] += amount;
        emit AccountCredited(account, token, currency, amount, nonce);
    }

    function _payAccount(bytes32 account, Currency currency, address to) internal returns (uint256 amount) {
        amount = accountBalance[account][currency];
        if (amount == 0) revert NothingToClaim();
        accountBalance[account][currency] = 0;
        accountPaid[account][currency] += amount;
        totalHeld[currency] -= amount;
        emit AccountPaid(account, currency, to, amount);
        _send(currency, to, amount);
    }

    function _balance(Currency currency) internal view returns (uint256) {
        address c = Currency.unwrap(currency);
        return c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this));
    }

    function _send(Currency currency, address to, uint256 amount) internal {
        address c = Currency.unwrap(currency);
        if (c == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert PayFailed();
        } else {
            IERC20(c).safeTransfer(to, amount);
        }
    }
}
