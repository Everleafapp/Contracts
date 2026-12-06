// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {LiquidityAmounts} from "v4-periphery/src/libraries/LiquidityAmounts.sol";
import {SqrtPrice} from "../../src/libraries/SqrtPrice.sol";
import {IPermit2Like} from "./Permit2Like.sol";

interface IV4PositionManager {
    function poolManager() external view returns (IPoolManager);
    function nextTokenId() external view returns (uint256);
    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external payable returns (int24);
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
    function ownerOf(uint256 id) external view returns (address);
    function getPositionLiquidity(uint256 tokenId) external view returns (uint128);
}

/// @notice Seeds a full-range LEAF pool on Uniswap v4 through the chain's PositionManager. Runs in the context of
///         the caller (the broadcasting treasury key in a script, a pranked address in tests).
library V4Seeding {
    using StateLibrary for IPoolManager;

    uint8 internal constant MINT_POSITION = 0x02;
    uint8 internal constant SETTLE_PAIR = 0x0d;
    uint8 internal constant SWEEP = 0x14;

    struct Params {
        IV4PositionManager positionManager;
        address permit2;
        address leaf;
        address quote; // address(0) = the native coin
        uint8 quoteDecimals;
        uint24 fee; // e.g. 3000 = 0.30 %
        int24 tickSpacing; // e.g. 60
        uint256 leafPriceE18; // quote per 1 LEAF, scaled 1e18 (the pump.fun price the admin enters)
        uint256 leafAmount; // LEAF to deposit
        uint256 quoteAmount; // quote to deposit (the binding side decides the liquidity; the rest stays with the caller)
        address lpOwner; // the locker
        address refundTo; // native left over is swept here
        int24 maxTickDrift; // if the pool already exists, its price must be within this many ticks of ours
    }

    error PoolPriceDrift(int24 have, int24 want);

    function poolKey(Params memory p) internal pure returns (PoolKey memory key, bool leafIs0) {
        leafIs0 = p.quote != address(0) && p.leaf < p.quote;
        (address a0, address a1) = leafIs0 ? (p.leaf, p.quote) : (p.quote, p.leaf);
        key = PoolKey({
            currency0: Currency.wrap(a0),
            currency1: Currency.wrap(a1),
            fee: p.fee,
            tickSpacing: p.tickSpacing,
            hooks: IHooks(address(0))
        });
    }

    function seed(Params memory p) internal returns (uint256 tokenId, uint128 liquidity, PoolKey memory key) {
        bool leafIs0;
        (key, leafIs0) = poolKey(p);
        uint160 sqrtP = _initialize(p, key, leafIs0);
        (uint256 a0, uint256 a1) = leafIs0 ? (p.leafAmount, p.quoteAmount) : (p.quoteAmount, p.leafAmount);
        liquidity = _liquidity(sqrtP, p.tickSpacing, a0, a1);
        _approve(p.permit2, Currency.unwrap(key.currency0), address(p.positionManager), a0);
        _approve(p.permit2, Currency.unwrap(key.currency1), address(p.positionManager), a1);
        tokenId = p.positionManager.nextTokenId();
        bool native = key.currency0.isAddressZero();
        p.positionManager.modifyLiquidities{value: native ? a0 : 0}(
            _payload(key, p, liquidity, a0, a1, native), block.timestamp + 600
        );
    }

    /// @dev Creates the pool at the entered price, or checks an existing pool's price is within the drift.
    function _initialize(Params memory p, PoolKey memory key, bool leafIs0) private returns (uint160 sqrtP) {
        uint160 want = SqrtPrice.fromPrice(p.leafPriceE18, leafIs0, 18, p.quoteDecimals);
        IPoolManager pm = p.positionManager.poolManager();
        p.positionManager.initializePool(key, want);
        int24 tick;
        (sqrtP, tick,,) = pm.getSlot0(key.toId());
        int24 wantTick = TickMath.getTickAtSqrtPrice(want);
        // somebody may have created the pool first at another price: refuse to seed into it
        if (tick > wantTick + p.maxTickDrift || tick < wantTick - p.maxTickDrift) revert PoolPriceDrift(tick, wantTick);
    }

    function _liquidity(uint160 sqrtP, int24 spacing, uint256 a0, uint256 a1) private pure returns (uint128) {
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtP,
            TickMath.getSqrtPriceAtTick(TickMath.minUsableTick(spacing)),
            TickMath.getSqrtPriceAtTick(TickMath.maxUsableTick(spacing)),
            a0,
            a1
        );
    }

    function _payload(PoolKey memory key, Params memory p, uint128 liquidity, uint256 a0, uint256 a1, bool native)
        private
        pure
        returns (bytes memory)
    {
        bytes memory actions = native
            ? abi.encodePacked(MINT_POSITION, SETTLE_PAIR, SWEEP)
            : abi.encodePacked(MINT_POSITION, SETTLE_PAIR);
        bytes[] memory params = new bytes[](native ? 3 : 2);
        params[0] = abi.encode(
            key,
            TickMath.minUsableTick(p.tickSpacing),
            TickMath.maxUsableTick(p.tickSpacing),
            uint256(liquidity),
            uint128(a0 + 1),
            uint128(a1 + 1),
            p.lpOwner,
            bytes("")
        );
        params[1] = abi.encode(key.currency0, key.currency1);
        if (native) params[2] = abi.encode(key.currency0, p.refundTo);
        return abi.encode(actions, params);
    }

    function _approve(address permit2, address token, address spender, uint256 amount) private {
        if (token == address(0)) return;
        IERC20(token).approve(permit2, amount);
        IPermit2Like(permit2).approve(token, spender, uint160(amount), uint48(block.timestamp + 3600));
    }
}
