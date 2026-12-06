// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IVault} from "infinity-core/src/interfaces/IVault.sol";
import {ILockCallback} from "infinity-core/src/interfaces/ILockCallback.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {Currency} from "infinity-core/src/types/Currency.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "infinity-core/src/types/BalanceDelta.sol";
import {TickMath} from "infinity-core/src/pool-cl/libraries/TickMath.sol";
import {ISwapAdapter} from "../interfaces/ISwapAdapter.sol";
import {IWETH} from "./IWETH.sol";

/// @title LeafInfinitySwapAdapter
/// @notice Exact-input, single-pool swaps on PancakeSwap Infinity CL (BNB Chain) for LeafFundedAccounts. `data` is the
///         pool key. A native-coin side is entered and left as WBNB. Holds nothing between calls.
contract LeafInfinitySwapAdapter is ISwapAdapter, ILockCallback {
    using SafeERC20 for IERC20;
    using BalanceDeltaLibrary for BalanceDelta;

    IVault public immutable vault;
    ICLPoolManager public immutable clPoolManager;
    IWETH public immutable wrappedNative;

    error NotVault();
    error WrongPool();
    error TooLittleOut(uint256 out, uint256 minOut);

    constructor(IVault vault_, ICLPoolManager cl, address wrappedNative_) {
        vault = vault_;
        clPoolManager = cl;
        wrappedNative = IWETH(wrappedNative_);
    }

    receive() external payable {}

    function _ext(Currency c) internal view returns (address) {
        return c.isNative() ? address(wrappedNative) : Currency.unwrap(c);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes calldata data)
        external
        returns (uint256 out)
    {
        PoolKey memory key = abi.decode(data, (PoolKey));
        if (address(key.poolManager) != address(clPoolManager)) revert WrongPool();
        bool zeroForOne;
        if (_ext(key.currency0) == tokenIn && _ext(key.currency1) == tokenOut) zeroForOne = true;
        else if (_ext(key.currency1) == tokenIn && _ext(key.currency0) == tokenOut) zeroForOne = false;
        else revert WrongPool();
        Currency cIn = zeroForOne ? key.currency0 : key.currency1;
        Currency cOut = zeroForOne ? key.currency1 : key.currency0;

        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        if (cIn.isNative()) wrappedNative.withdraw(amountIn);
        (uint256 paid, uint256 got) = abi.decode(vault.lock(abi.encode(key, zeroForOne, amountIn)), (uint256, uint256));
        out = got;
        if (out < minOut) revert TooLittleOut(out, minOut);
        if (cOut.isNative()) wrappedNative.deposit{value: out}();
        IERC20(tokenOut).safeTransfer(msg.sender, out);
        if (paid < amountIn) {
            if (cIn.isNative()) wrappedNative.deposit{value: amountIn - paid}();
            IERC20(tokenIn).safeTransfer(msg.sender, amountIn - paid);
        }
    }

    function lockAcquired(bytes calldata raw) external returns (bytes memory) {
        if (msg.sender != address(vault)) revert NotVault();
        (PoolKey memory key, bool zeroForOne, uint256 amountIn) = abi.decode(raw, (PoolKey, bool, uint256));
        BalanceDelta d = clPoolManager.swap(
            key,
            ICLPoolManager.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_RATIO + 1 : TickMath.MAX_SQRT_RATIO - 1
            }),
            ""
        );
        int128 dIn = zeroForOne ? d.amount0() : d.amount1();
        int128 dOut = zeroForOne ? d.amount1() : d.amount0();
        uint256 paid = uint256(uint128(-dIn));
        uint256 got = uint256(uint128(dOut));
        Currency cIn = zeroForOne ? key.currency0 : key.currency1;
        Currency cOut = zeroForOne ? key.currency1 : key.currency0;
        if (cIn.isNative()) {
            vault.settle{value: paid}();
        } else {
            vault.sync(cIn);
            IERC20(Currency.unwrap(cIn)).safeTransfer(address(vault), paid);
            vault.settle();
        }
        vault.take(cOut, address(this), got);
        return abi.encode(paid, got);
    }
}
