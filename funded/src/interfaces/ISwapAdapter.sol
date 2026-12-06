// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice A swap venue a LeafFundedAccount may trade through. The adapter pulls exactly `amountIn` of `tokenIn` from the
///         caller and must send every unit of `tokenOut` it gets back to the caller. The account never trusts this:
///         it measures its own balances before and after, and checks the result against its price source.
interface ISwapAdapter {
    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes calldata data)
        external
        returns (uint256 amountOut);
}
