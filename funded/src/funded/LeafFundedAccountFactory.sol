// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {LeafChallengeRegistry} from "./LeafChallengeRegistry.sol";
import {LeafStakePool} from "./LeafStakePool.sol";
import {LeafFundedAccount} from "./LeafFundedAccount.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @title LeafFundedAccountFactory
/// @notice Opens funded accounts for agents that passed a challenge, and holds every rule the accounts read:
///         the FUNDED_LIVE switch (off by default), treasury allocation caps (per account and in total), allowlisted
///         swap adapters and tokens, the self-dealing blocklist, keepers, the price source and the profit split.
contract LeafFundedAccountFactory is Ownable2Step {
    using SafeERC20 for IERC20;

    struct TokenInfo {
        bool allowed;
        uint64 createdAt; // token's launch time, as the attester read it
        uint128 liquidity; // pool depth in base units, as the attester read it
    }

    struct Risk {
        uint16 maxPositionBps; // one token's value / equity
        uint8 maxOpenPositions; // distinct non-base tokens held
        uint16 maxSlippageBps; // trade result vs the price source
        uint8 leverage; // account size <= stake value x leverage
    }

    uint16 public constant MAX_SLIPPAGE_CAP = 1_000; // 10 %

    IERC20 public immutable base;
    LeafChallengeRegistry public immutable challenges;
    LeafStakePool public immutable stakePool;
    address public immutable implementation;

    IPriceSource public priceSource;
    address public treasury;
    address public attester;

    bool public fundedLive; // FUNDED_LIVE: no account opens or trades while false
    uint256 public maxPerAccount;
    uint256 public totalCap;
    uint256 public totalAllocated;

    uint16 public ownerShareBps = 8_000; // profit split: 80 % owner / 20 % treasury
    uint64 public payoutInterval = 7 days;
    Risk public risk = Risk({maxPositionBps: 2_500, maxOpenPositions: 5, maxSlippageBps: 100, leverage: 5});
    uint64 public minTokenAge = 7 days;
    uint128 public minLiquidity;

    mapping(address => bool) public isAdapter;
    mapping(address => bool) public isKeeper;
    mapping(address => TokenInfo) public tokens;
    mapping(address account => mapping(address token => bool)) public blocked;
    mapping(address => bool) public isAccount;
    mapping(bytes32 ownerId => address) public accountOf;

    event FundedLiveSet(bool live);
    event CapsSet(uint256 maxPerAccount, uint256 totalCap);
    event SplitSet(uint16 ownerShareBps, uint64 payoutInterval);
    event RiskSet(Risk risk);
    event TokenRulesSet(uint64 minTokenAge, uint128 minLiquidity);
    event AdapterSet(address indexed adapter, bool allowed);
    event KeeperSet(address indexed keeper, bool allowed);
    event TokenSet(address indexed token, bool allowed, uint64 createdAt, uint128 liquidity);
    event BlockedSet(address indexed account, address indexed token, bool isBlocked);
    event PriceSourceSet(address source);
    event TreasurySet(address treasury);
    event AttesterSet(address attester);
    event AccountOpened(address indexed account, bytes32 indexed ownerId, address indexed owner, address agent, uint256 challengeId, uint256 size, uint256 stakeLocked);
    event AccountClosed(address indexed account, uint256 principal);

    error NotLive();
    error ZeroAddress();
    error BadParam();
    error HasAccount(address account);
    error OverCap(uint256 requested, uint256 room);
    error TooSmall();
    error NotAttester();
    error NotKeeper();
    error NotAccount();

    constructor(
        address owner_,
        address base_,
        address challenges_,
        address stakePool_,
        address priceSource_,
        address treasury_,
        address attester_
    ) Ownable(owner_) {
        if (base_ == address(0) || challenges_ == address(0) || stakePool_ == address(0) || treasury_ == address(0)) {
            revert ZeroAddress();
        }
        base = IERC20(base_);
        challenges = LeafChallengeRegistry(challenges_);
        stakePool = LeafStakePool(stakePool_);
        priceSource = IPriceSource(priceSource_);
        treasury = treasury_;
        attester = attester_;
        implementation = address(new LeafFundedAccount());
    }

    // ---------------------------------------------------------------- admin

    function setFundedLive(bool live) external onlyOwner {
        fundedLive = live;
        emit FundedLiveSet(live);
    }

    function setCaps(uint256 maxPerAccount_, uint256 totalCap_) external onlyOwner {
        maxPerAccount = maxPerAccount_;
        totalCap = totalCap_;
        emit CapsSet(maxPerAccount_, totalCap_);
    }

    function setSplit(uint16 ownerShareBps_, uint64 payoutInterval_) external onlyOwner {
        if (ownerShareBps_ > 10_000) revert BadParam();
        ownerShareBps = ownerShareBps_;
        payoutInterval = payoutInterval_;
        emit SplitSet(ownerShareBps_, payoutInterval_);
    }

    function setRisk(Risk calldata r) external onlyOwner {
        if (r.maxPositionBps == 0 || r.maxPositionBps > 10_000 || r.maxSlippageBps > MAX_SLIPPAGE_CAP || r.leverage == 0) {
            revert BadParam();
        }
        risk = r;
        emit RiskSet(r);
    }

    function setTokenRules(uint64 minTokenAge_, uint128 minLiquidity_) external onlyOwner {
        minTokenAge = minTokenAge_;
        minLiquidity = minLiquidity_;
        emit TokenRulesSet(minTokenAge_, minLiquidity_);
    }

    function setAdapter(address a, bool allowed) external onlyOwner {
        isAdapter[a] = allowed;
        emit AdapterSet(a, allowed);
    }

    function setKeeper(address k, bool allowed) external onlyOwner {
        isKeeper[k] = allowed;
        emit KeeperSet(k, allowed);
    }

    function setPriceSource(address s) external onlyOwner {
        if (s == address(0)) revert ZeroAddress();
        priceSource = IPriceSource(s);
        emit PriceSourceSet(s);
    }

    function setTreasury(address t) external onlyOwner {
        if (t == address(0)) revert ZeroAddress();
        treasury = t;
        emit TreasurySet(t);
    }

    function setAttester(address a) external onlyOwner {
        attester = a;
        emit AttesterSet(a);
    }

    // ---------------------------------------------------------------- attester: token lists

    modifier onlyAttesterOrOwner() {
        if (msg.sender != attester && msg.sender != owner()) revert NotAttester();
        _;
    }

    /// @notice Lists a token as tradable (deep liquidity, old enough: the attester reads both from chain data).
    function setToken(address token, bool allowed, uint64 createdAt, uint128 liquidity) external onlyAttesterOrOwner {
        if (token == address(base)) revert BadParam();
        tokens[token] = TokenInfo(allowed, createdAt, liquidity);
        emit TokenSet(token, allowed, createdAt, liquidity);
    }

    /// @notice Self-dealing guard: tokens launched by the account owner's wallets or wallets linked to them.
    function setBlocked(address account, address[] calldata list, bool isBlocked) external onlyAttesterOrOwner {
        for (uint256 i; i < list.length; i++) {
            blocked[account][list[i]] = isBlocked;
            emit BlockedSet(account, list[i], isBlocked);
        }
    }

    /// @notice May `account` buy or sell `token`? The base coin always; others only if listed, old enough, deep
    ///         enough and not on the account's blocklist.
    function tradable(address account, address token) external view returns (bool) {
        if (token == address(base)) return true;
        TokenInfo memory t = tokens[token];
        return t.allowed && block.timestamp >= uint256(t.createdAt) + minTokenAge && t.liquidity >= minLiquidity
            && !blocked[account][token];
    }

    // ---------------------------------------------------------------- accounts

    /// @notice Opens a funded account from a passed challenge. Treasury money moves from `treasury` (which approves
    ///         this factory up to the total cap) into the new account. Size = min(requested, tier size, per-account
    ///         cap, stake value x leverage, room under the total cap).
    function openAccount(uint256 challengeId, uint256 requestedSize) external onlyOwner returns (address account) {
        if (!fundedLive) revert NotLive();
        (LeafChallengeRegistry.Challenge memory c, LeafChallengeRegistry.Tier memory t) = challenges.consumePass(challengeId);
        if (accountOf[c.ownerId] != address(0)) revert HasAccount(accountOf[c.ownerId]);

        Risk memory r = risk;
        uint256 size = requestedSize;
        if (size > t.accountSize) size = t.accountSize;
        if (size > maxPerAccount) size = maxPerAccount;
        uint256 byStake = stakePool.freeStakeValue(c.wallet) * r.leverage;
        if (size > byStake) size = byStake;
        uint256 room = totalCap > totalAllocated ? totalCap - totalAllocated : 0; // the cap may be lowered below what is out
        if (size > room) revert OverCap(size, room);
        if (size == 0) revert TooSmall();

        uint256 stakeTokens = stakePool.tokensFor(size / r.leverage);
        account = Clones.clone(implementation);
        isAccount[account] = true;
        accountOf[c.ownerId] = account;
        totalAllocated += size;
        stakePool.lock(c.wallet, account, stakeTokens);
        LeafFundedAccount(account).initialize(c.ownerId, c.wallet, c.agent, size, t.maxDrawdownBps, t.dailyLossBps, stakeTokens);
        base.safeTransferFrom(treasury, account, size);
        emit AccountOpened(account, c.ownerId, c.wallet, c.agent, challengeId, size, stakeTokens);
    }

    /// @notice Admin stop for one account: freezes it; the keeper then unwinds and settles.
    function freezeAccount(address account) external {
        if (msg.sender != owner() && !isKeeper[msg.sender]) revert NotKeeper();
        LeafFundedAccount(account).freeze();
    }

    /// @notice Called by an account when it settles: its principal is back in the treasury.
    function onClosed(bytes32 ownerId, uint256 principal) external {
        if (!isAccount[msg.sender]) revert NotAccount();
        totalAllocated -= principal;
        if (accountOf[ownerId] == msg.sender) delete accountOf[ownerId];
        emit AccountClosed(msg.sender, principal);
    }

    function riskParams() external view returns (Risk memory) {
        return risk;
    }
}
