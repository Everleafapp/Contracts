// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

interface IFactoryView {
    struct Risk {
        uint16 maxPositionBps;
        uint8 maxOpenPositions;
        uint16 maxSlippageBps;
        uint8 leverage;
    }

    function base() external view returns (IERC20);
    function stakePool() external view returns (IStakePoolSlash);
    function priceSource() external view returns (IPriceSource);
    function treasury() external view returns (address);
    function fundedLive() external view returns (bool);
    function isAdapter(address) external view returns (bool);
    function isKeeper(address) external view returns (bool);
    function tradable(address account, address token) external view returns (bool);
    function riskParams() external view returns (Risk memory);
    function ownerShareBps() external view returns (uint16);
    function payoutInterval() external view returns (uint64);
    function onClosed(bytes32 ownerId, uint256 principal) external;
}

interface IStakePoolSlash {
    function slash(address owner, uint256 amount) external returns (uint256);
    function unlock(address owner, uint256 amount) external;
    function tokensFor(uint256 baseAmount) external view returns (uint256);
}

/// @title LeafFundedAccount
/// @notice One agent's account of treasury money. The agent's key may only call `trade`, which swaps through an
///         allowlisted adapter between the base coin and allowlisted tokens, and every trade must come back to this
///         account within the slippage cap of the time-weighted price source. Limits: max position size, max open
///         positions, daily loss and total drawdown (valued from the account's own balances). A breach freezes the
///         account; a keeper unwinds it to the base coin; settling returns everything to the treasury, pays the
///         owner their profit share, and slashes the owner's stake for losses past the slash threshold.
///         There is no function that sends principal anywhere but the treasury.
contract LeafFundedAccount is Initializable, ReentrancyGuardTransient {
    using SafeERC20 for IERC20;
    using EnumerableSet for EnumerableSet.AddressSet;

    enum State {
        Active,
        Frozen,
        Closed
    }

    IFactoryView public factory;
    bytes32 public ownerId;
    address public owner; // payout address (the owner's wallet)
    address public agent; // trading key
    uint256 public principal;
    uint16 public maxDrawdownBps;
    uint16 public dailyLossBps;
    uint256 public stakeLocked; // stake tokens locked behind this account
    State public state;
    uint64 public currentDay;
    uint256 public dayStartEquity;
    uint64 public lastPayoutAt;
    uint256 public paidToOwner;
    uint256 public paidToTreasury;

    EnumerableSet.AddressSet internal _held;

    event Traded(address indexed adapter, address indexed tokenIn, address indexed tokenOut, uint256 spent, uint256 received, uint256 valueIn, uint256 valueOut);
    event Frozen(uint8 reason, uint256 equity);
    event Unwound(address indexed token, uint256 spent, uint256 received);
    event PaidOut(uint256 profit, uint256 toOwner, uint256 toTreasury);
    event Settled(uint256 finalBalance, uint256 loss, uint256 stakeSlashed, uint256 toOwner, uint256 toTreasury);

    uint8 public constant REASON_DRAWDOWN = 1;
    uint8 public constant REASON_DAILY_LOSS = 2;
    uint8 public constant REASON_ADMIN = 3;

    error NotAgent();
    error NotKeeper();
    error NotFactory();
    error NotActive();
    error NotFrozen();
    error NotLive();
    error AdapterNotAllowed(address adapter);
    error TokenNotAllowed(address token);
    error SameToken();
    error BadSwap(uint256 spent, uint256 received);
    error SlippageTooHigh(uint256 valueIn, uint256 valueOut);
    error PositionTooLarge(uint256 positionValue, uint256 maxValue);
    error TooManyPositions(uint256 count);
    error StillHolding(uint256 count);
    error NoProfit();
    error PayoutTooSoon(uint64 next);
    error MustSellToBase();

    constructor() {
        _disableInitializers();
    }

    function initialize(
        bytes32 ownerId_,
        address owner_,
        address agent_,
        uint256 principal_,
        uint16 maxDrawdownBps_,
        uint16 dailyLossBps_,
        uint256 stakeLocked_
    ) external initializer {
        factory = IFactoryView(msg.sender);
        ownerId = ownerId_;
        owner = owner_;
        agent = agent_;
        principal = principal_;
        maxDrawdownBps = maxDrawdownBps_;
        dailyLossBps = dailyLossBps_;
        stakeLocked = stakeLocked_;
        currentDay = uint64(block.timestamp / 1 days);
        dayStartEquity = principal_;
        lastPayoutAt = uint64(block.timestamp);
    }

    // ---------------------------------------------------------------- views

    function base() public view returns (IERC20) {
        return factory.base();
    }

    function heldTokens() external view returns (address[] memory) {
        return _held.values();
    }

    /// @notice Base balance + every held token valued through the price source.
    function equity() public view returns (uint256 e) {
        IPriceSource ps = factory.priceSource();
        e = base().balanceOf(address(this));
        uint256 n = _held.length();
        for (uint256 i; i < n; i++) {
            address t = _held.at(i);
            e += ps.toBase(t, IERC20(t).balanceOf(address(this)));
        }
    }

    function drawdownFloor() public view returns (uint256) {
        return principal * (10_000 - maxDrawdownBps) / 10_000;
    }

    function dailyFloor() public view returns (uint256) {
        return dayStartEquity * (10_000 - dailyLossBps) / 10_000;
    }

    // ---------------------------------------------------------------- agent

    /// @notice The agent's only power: swap `amountIn` of `tokenIn` for `tokenOut` through an allowlisted adapter.
    function trade(address adapter, address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes calldata data)
        external
        nonReentrant
        returns (uint256 received)
    {
        if (msg.sender != agent) revert NotAgent();
        if (state != State.Active) revert NotActive();
        IFactoryView f = factory;
        if (!f.fundedLive()) revert NotLive();
        if (!f.isAdapter(adapter)) revert AdapterNotAllowed(adapter);
        if (tokenIn == tokenOut) revert SameToken();
        if (!f.tradable(address(this), tokenIn)) revert TokenNotAllowed(tokenIn);
        if (!f.tradable(address(this), tokenOut)) revert TokenNotAllowed(tokenOut);

        _rollDay();
        uint256 spent;
        (spent, received) = _swap(adapter, tokenIn, tokenOut, amountIn, minOut, data);

        // limits on what the agent now holds
        IFactoryView.Risk memory r = f.riskParams();
        if (_held.length() > r.maxOpenPositions) revert TooManyPositions(_held.length());
        uint256 e = equity();
        if (tokenOut != address(base())) {
            uint256 pos = f.priceSource().toBase(tokenOut, IERC20(tokenOut).balanceOf(address(this)));
            uint256 maxPos = e * r.maxPositionBps / 10_000;
            if (pos > maxPos) revert PositionTooLarge(pos, maxPos);
        }
        _checkLimits(e);
    }

    // ---------------------------------------------------------------- keeper / anyone

    /// @notice Anyone may check the limits at current valuations; a breach freezes the account.
    function checkRisk() external nonReentrant returns (bool frozen) {
        if (state != State.Active) return state == State.Frozen;
        _rollDay();
        _checkLimits(equity());
        return state == State.Frozen;
    }

    /// @notice The factory (admin or keeper) stops the account.
    function freeze() external {
        if (msg.sender != address(factory)) revert NotFactory();
        if (state == State.Active) {
            state = State.Frozen;
            emit Frozen(REASON_ADMIN, 0);
        }
    }

    /// @notice A keeper sells a held token back to the base coin, through an allowlisted adapter and within the
    ///         same slippage cap. Only when frozen. Works for any held token, listed or not, so nothing can be stuck.
    function unwind(address adapter, address token, uint256 amountIn, uint256 minOut, bytes calldata data)
        external
        nonReentrant
        returns (uint256 received)
    {
        IFactoryView f = factory;
        if (!f.isKeeper(msg.sender)) revert NotKeeper();
        if (state != State.Frozen) revert NotFrozen();
        if (!f.isAdapter(adapter)) revert AdapterNotAllowed(adapter);
        address b = address(base());
        if (token == b) revert MustSellToBase();
        uint256 spent;
        (spent, received) = _swap(adapter, token, b, amountIn, minOut, data);
        emit Unwound(token, spent, received);
    }

    /// @notice Pays out realized profit while the account is flat (only the base coin held): the owner's share to
    ///         the owner, the rest to the treasury. Principal stays.
    function payout() external nonReentrant {
        if (state != State.Active) revert NotActive();
        if (_held.length() != 0) revert StillHolding(_held.length());
        uint64 next = lastPayoutAt + factory.payoutInterval();
        if (block.timestamp < next) revert PayoutTooSoon(next);
        uint256 bal = base().balanceOf(address(this));
        if (bal <= principal) revert NoProfit();
        uint256 profit = bal - principal;
        (uint256 toOwner, uint256 toTreasury) = _split(profit);
        lastPayoutAt = uint64(block.timestamp);
        dayStartEquity = dayStartEquity > profit ? dayStartEquity - profit : principal;
        _payOut(toOwner, toTreasury);
        emit PaidOut(profit, toOwner, toTreasury);
    }

    /// @notice Closes a frozen, fully unwound account: profit is split as in `payout`, everything else (principal)
    ///         goes to the treasury; a loss past the drawdown floor is slashed from the owner's stake first.
    function settle() external nonReentrant {
        if (state != State.Frozen) revert NotFrozen();
        if (_held.length() != 0) revert StillHolding(_held.length());
        state = State.Closed;
        IERC20 b = base();
        uint256 bal = b.balanceOf(address(this));
        uint256 loss;
        uint256 slashed;
        uint256 toOwner;
        uint256 toTreasury;
        IStakePoolSlash sp = factory.stakePool();
        if (bal < principal) {
            loss = principal - bal;
            uint256 floor = drawdownFloor();
            // losses down to the drawdown floor are the treasury's risk capital; the part past it is the owner's
            if (bal < floor) {
                uint256 excess = floor - bal;
                uint256 want = sp.tokensFor(excess);
                if (want > stakeLocked) want = stakeLocked; // only what backs this account
                if (want != 0) slashed = sp.slash(owner, want);
            }
            toTreasury = bal;
        } else {
            (toOwner, toTreasury) = _split(bal - principal);
            toTreasury += principal;
        }
        if (stakeLocked > slashed) sp.unlock(owner, stakeLocked - slashed);
        if (toOwner != 0) b.safeTransfer(owner, toOwner);
        if (toTreasury != 0) b.safeTransfer(factory.treasury(), toTreasury);
        paidToOwner += toOwner;
        paidToTreasury += toTreasury;
        factory.onClosed(ownerId, principal);
        emit Settled(bal, loss, slashed, toOwner, toTreasury);
    }

    // ---------------------------------------------------------------- internals

    function _split(uint256 profit) internal view returns (uint256 toOwner, uint256 toTreasury) {
        toOwner = profit * factory.ownerShareBps() / 10_000;
        toTreasury = profit - toOwner;
    }

    function _payOut(uint256 toOwner, uint256 toTreasury) internal {
        IERC20 b = base();
        if (toOwner != 0) b.safeTransfer(owner, toOwner);
        if (toTreasury != 0) b.safeTransfer(factory.treasury(), toTreasury);
        paidToOwner += toOwner;
        paidToTreasury += toTreasury;
    }

    function _rollDay() internal {
        uint64 d = uint64(block.timestamp / 1 days);
        if (d != currentDay) {
            currentDay = d;
            dayStartEquity = equity();
        }
    }

    function _checkLimits(uint256 e) internal {
        if (e < drawdownFloor()) {
            state = State.Frozen;
            emit Frozen(REASON_DRAWDOWN, e);
        } else if (e < dailyFloor()) {
            state = State.Frozen;
            emit Frozen(REASON_DAILY_LOSS, e);
        }
    }

    struct Swap {
        address adapter;
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 minOut;
    }

    /// @dev Approves exactly `amountIn`, calls the adapter, clears the approval, and trusts only its own balances.
    function _swap(address adapter, address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes calldata data)
        internal
        returns (uint256 spent, uint256 received)
    {
        return _swapS(Swap(adapter, tokenIn, tokenOut, amountIn, minOut), data);
    }

    function _swapS(Swap memory s, bytes calldata data) internal returns (uint256 spent, uint256 received) {
        uint256 inBefore = IERC20(s.tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(s.tokenOut).balanceOf(address(this));
        IERC20(s.tokenIn).forceApprove(s.adapter, s.amountIn);
        ISwapAdapter(s.adapter).swap(s.tokenIn, s.tokenOut, s.amountIn, s.minOut, data);
        IERC20(s.tokenIn).forceApprove(s.adapter, 0);
        uint256 inAfter = IERC20(s.tokenIn).balanceOf(address(this));
        uint256 outAfter = IERC20(s.tokenOut).balanceOf(address(this));
        if (inAfter > inBefore || outAfter < outBefore) revert BadSwap(0, 0);
        spent = inBefore - inAfter;
        received = outAfter - outBefore;
        if (spent == 0 || spent > s.amountIn || received < s.minOut || received == 0) revert BadSwap(spent, received);

        address b = address(factory.base());
        _checkValue(s.adapter, s.tokenIn, s.tokenOut, spent, received, b);

        if (s.tokenOut != b) _held.add(s.tokenOut);
        if (s.tokenIn != b && inAfter == 0) _held.remove(s.tokenIn);
    }

    /// @dev The result must match the time-weighted price within the slippage cap (sandwich / bad-route guard).
    function _checkValue(address adapter, address tokenIn, address tokenOut, uint256 spent, uint256 received, address b)
        internal
    {
        IPriceSource ps = factory.priceSource();
        uint256 valueIn = tokenIn == b ? spent : ps.toBase(tokenIn, spent);
        uint256 valueOut = tokenOut == b ? received : ps.toBase(tokenOut, received);
        uint16 slip = factory.riskParams().maxSlippageBps;
        if (valueOut * 10_000 < valueIn * (10_000 - slip)) revert SlippageTooHigh(valueIn, valueOut);
        emit Traded(adapter, tokenIn, tokenOut, spent, received, valueIn, valueOut);
    }
}
