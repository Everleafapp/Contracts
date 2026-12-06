// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice Reads a concentrated-liquidity pool's current tick. Only the TWAP oracle reads it, never valuation directly.
interface ISpotReader {
    function spotTick(bytes32 poolId) external view returns (int24);
}
