// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @notice Who may lock and slash stake: the funded-account factory answers for its accounts.
interface IAccountRegistry {
    function isAccount(address a) external view returns (bool);
}

/// @title LeafStakePool
/// @notice Agent owners stake a token (LEAF once it exists; until then a token the admin picks). Stake backs a funded
///         account: part of it is locked while the account runs, and losses past the account's drawdown are slashed
///         from it to the treasury. Unstaking waits an unbonding delay, and stake that is unbonding can still be
///         slashed, so an owner cannot run from a loss. Stake is valued only through a time-weighted price source,
///         never a pool's spot price.
contract LeafStakePool is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct Stake {
        uint256 active; // bonded, counts towards account size
        uint256 locked; // part of `active` that backs a running funded account
        uint256 unbonding; // requested out, still slashable
        uint64 unlockAt; // when `unbonding` may be withdrawn
    }

    uint64 public constant MAX_UNBONDING = 90 days;

    IERC20 public stakeToken;
    bool public stakeTokenFinal;
    IPriceSource public priceSource;
    IAccountRegistry public registry;
    address public treasury;
    uint64 public unbondingDelay = 14 days;

    mapping(address owner => Stake) public stakes;
    uint256 public totalActive;
    uint256 public totalUnbonding;

    event StakeTokenSet(address token, bool isFinal);
    event PriceSourceSet(address source);
    event RegistrySet(address registry);
    event TreasurySet(address treasury);
    event UnbondingDelaySet(uint64 delay);
    event Staked(address indexed owner, uint256 amount);
    event UnstakeRequested(address indexed owner, uint256 amount, uint64 unlockAt);
    event Withdrawn(address indexed owner, uint256 amount);
    event Locked(address indexed owner, address indexed account, uint256 amount);
    event Unlocked(address indexed owner, address indexed account, uint256 amount);
    event Slashed(address indexed owner, address indexed account, uint256 requested, uint256 slashed);

    error StakeTokenIsFinal();
    error PoolNotEmpty();
    error NoStakeToken();
    error ZeroAmount();
    error ZeroAddress();
    error InsufficientFree(uint256 free, uint256 amount);
    error StillUnbonding(uint64 unlockAt);
    error NotAccount(address caller);
    error DelayTooLong();

    constructor(address owner_, address treasury_) Ownable(owner_) {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
    }

    // ---------------------------------------------------------------- admin

    /// @notice Picks the staked token. May change only while nothing is staked or unbonding, and never after
    ///         `isFinal` (LEAF's launch day: the admin sets LEAF with isFinal = true).
    function setStakeToken(address token, bool isFinal) external onlyOwner {
        if (stakeTokenFinal) revert StakeTokenIsFinal();
        if (totalActive != 0 || totalUnbonding != 0) revert PoolNotEmpty();
        if (token == address(0)) revert ZeroAddress();
        stakeToken = IERC20(token);
        stakeTokenFinal = isFinal;
        emit StakeTokenSet(token, isFinal);
    }

    function setPriceSource(address source) external onlyOwner {
        priceSource = IPriceSource(source);
        emit PriceSourceSet(source);
    }

    function setRegistry(address registry_) external onlyOwner {
        registry = IAccountRegistry(registry_);
        emit RegistrySet(registry_);
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function setUnbondingDelay(uint64 d) external onlyOwner {
        if (d > MAX_UNBONDING) revert DelayTooLong();
        unbondingDelay = d;
        emit UnbondingDelaySet(d);
    }

    // ---------------------------------------------------------------- owners

    function stake(uint256 amount) external nonReentrant {
        if (address(stakeToken) == address(0)) revert NoStakeToken();
        if (amount == 0) revert ZeroAmount();
        uint256 before = stakeToken.balanceOf(address(this));
        stakeToken.safeTransferFrom(msg.sender, address(this), amount);
        uint256 got = stakeToken.balanceOf(address(this)) - before; // fee-on-transfer safe
        stakes[msg.sender].active += got;
        totalActive += got;
        emit Staked(msg.sender, got);
    }

    /// @notice Moves free (unlocked) stake to unbonding. Restarts the unbonding clock for everything unbonding.
    function requestUnstake(uint256 amount) external {
        Stake storage s = stakes[msg.sender];
        uint256 free = s.active - s.locked;
        if (amount == 0) revert ZeroAmount();
        if (amount > free) revert InsufficientFree(free, amount);
        s.active -= amount;
        s.unbonding += amount;
        s.unlockAt = uint64(block.timestamp) + unbondingDelay;
        totalActive -= amount;
        totalUnbonding += amount;
        emit UnstakeRequested(msg.sender, amount, s.unlockAt);
    }

    function withdraw() external nonReentrant {
        Stake storage s = stakes[msg.sender];
        if (block.timestamp < s.unlockAt) revert StillUnbonding(s.unlockAt);
        uint256 amount = s.unbonding;
        if (amount == 0) revert ZeroAmount();
        s.unbonding = 0;
        totalUnbonding -= amount;
        stakeToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    // ---------------------------------------------------------------- views

    function freeStake(address owner) public view returns (uint256) {
        Stake memory s = stakes[owner];
        return s.active - s.locked;
    }

    /// @notice The owner's active stake valued in the base currency through the time-weighted price source.
    function stakeValue(address owner) external view returns (uint256) {
        return priceSource.toBase(address(stakeToken), stakes[owner].active);
    }

    /// @notice Free stake valued through the price source.
    function freeStakeValue(address owner) external view returns (uint256) {
        return priceSource.toBase(address(stakeToken), freeStake(owner));
    }

    /// @notice Stake tokens worth `baseAmount` at the time-weighted price.
    function tokensFor(uint256 baseAmount) external view returns (uint256) {
        return priceSource.fromBase(address(stakeToken), baseAmount);
    }

    // ---------------------------------------------------------------- accounts

    modifier onlyAccount() {
        if (address(registry) == address(0) || !registry.isAccount(msg.sender)) revert NotAccount(msg.sender);
        _;
    }

    /// @notice The registry (factory) locks stake behind a new account. Called by the factory itself.
    function lock(address owner, address account, uint256 amount) external {
        if (msg.sender != address(registry) || address(registry) == address(0)) revert NotAccount(msg.sender);
        Stake storage s = stakes[owner];
        uint256 free = s.active - s.locked;
        if (amount > free) revert InsufficientFree(free, amount);
        s.locked += amount;
        emit Locked(owner, account, amount);
    }

    /// @notice A closing account frees what it locked (whatever is left of it after slashing).
    function unlock(address owner, uint256 amount) external onlyAccount {
        Stake storage s = stakes[owner];
        if (amount > s.locked) amount = s.locked;
        s.locked -= amount;
        emit Unlocked(owner, msg.sender, amount);
    }

    /// @notice Slashes up to `amount` stake tokens from `owner` to the treasury: first active (locked first), then
    ///         unbonding. Never takes more than the owner has. Returns what was taken.
    function slash(address owner, uint256 amount) external onlyAccount nonReentrant returns (uint256 taken) {
        Stake storage s = stakes[owner];
        uint256 fromActive = amount < s.active ? amount : s.active;
        s.active -= fromActive;
        s.locked = s.locked > fromActive ? s.locked - fromActive : 0;
        if (s.locked > s.active) s.locked = s.active;
        totalActive -= fromActive;
        uint256 rest = amount - fromActive;
        uint256 fromUnbonding = rest < s.unbonding ? rest : s.unbonding;
        s.unbonding -= fromUnbonding;
        totalUnbonding -= fromUnbonding;
        taken = fromActive + fromUnbonding;
        if (taken != 0) stakeToken.safeTransfer(treasury, taken);
        emit Slashed(owner, msg.sender, amount, taken);
    }
}
