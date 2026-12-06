// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {IWETH} from "./IWETH.sol";

/// @title LeafV4SwapAdapter
/// @notice Exact-input, single-pool swaps on Uniswap v4 for LeafFundedAccounts. `data` is the pool key. The account only
///         holds ERC-20s, so a native-coin side of a pool is entered and left as the wrapped native token.
///         Holds nothing between calls: unused input goes back to the caller, all output goes to the caller.
contract LeafV4SwapAdapter is ISwapAdapter, IUnlockCallback {
    using SafeERC20 for IERC20;
    using BalanceDeltaLibrary for BalanceDelta;

    IPoolManager public immutable poolManager;
    IWETH public immutable wrappedNative;

    error NotPoolManager();
    error WrongPool();
    error TooLittleOut(uint256 out, uint256 minOut);

    constructor(IPoolManager pm, address wrappedNative_) {
        poolManager = pm;
        wrappedNative = IWETH(wrappedNative_);
    }

    receive() external payable {}

    function _ext(Currency c) internal view returns (address) {
        return c.isAddressZero() ? address(wrappedNative) : Currency.unwrap(c);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes calldata data)
        external
        returns (uint256 out)
    {
        PoolKey memory key = abi.decode(data, (PoolKey));
        bool zeroForOne;
        if (_ext(key.currency0) == tokenIn && _ext(key.currency1) == tokenOut) zeroForOne = true;
        else if (_ext(key.currency1) == tokenIn && _ext(key.currency0) == tokenOut) zeroForOne = false;
        else revert WrongPool();
        Currency cIn = zeroForOne ? key.currency0 : key.currency1;
        Currency cOut = zeroForOne ? key.currency1 : key.currency0;

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        if (cIn.isAddressZero()) wrappedNative.withdraw(amountIn);
        (uint256 paid, uint256 got) =
            abi.decode(poolManager.unlock(abi.encode(key, zeroForOne, amountIn)), (uint256, uint256));
        out = got;
        if (out < minOut) revert TooLittleOut(out, minOut);
        if (cOut.isAddressZero()) wrappedNative.deposit{value: out}();
        IERC20(tokenOut).safeTransfer(msg.sender, out);
        if (paid < amountIn) {
            if (cIn.isAddressZero()) wrappedNative.deposit{value: amountIn - paid}();
            IERC20(tokenIn).safeTransfer(msg.sender, amountIn - paid);
        }
    }

    function unlockCallback(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (PoolKey memory key, bool zeroForOne, uint256 amountIn) = abi.decode(raw, (PoolKey, bool, uint256));
        BalanceDelta d = poolManager.swap(
            key,
            IPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        int128 dIn = zeroForOne ? d.amount0() : d.amount1();
        int128 dOut = zeroForOne ? d.amount1() : d.amount0();
        uint256 paid = uint256(uint128(-dIn));
        uint256 got = uint256(uint128(dOut));
        Currency cIn = zeroForOne ? key.currency0 : key.currency1;
        Currency cOut = zeroForOne ? key.currency1 : key.currency0;
        if (cIn.isAddressZero()) {
            poolManager.settle{value: paid}();
        } else {
            poolManager.sync(cIn);
            IERC20(Currency.unwrap(cIn)).safeTransfer(address(poolManager), paid);
            poolManager.settle();
        }
        poolManager.take(cOut, address(this), got);
        return abi.encode(paid, got);
    }
}
