// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {ISpotReader} from "../interfaces/ISpotReader.sol";

/// @notice Reads a Uniswap v4 pool's tick (for LeafPoolTwapOracle only).
contract LeafV4SpotReader is ISpotReader {
    using StateLibrary for IPoolManager;

    IPoolManager public immutable poolManager;

    constructor(IPoolManager pm) {
        poolManager = pm;
    }

    function spotTick(bytes32 poolId) external view returns (int24 tick) {
        uint160 sqrtP;
        (sqrtP, tick,,) = poolManager.getSlot0(PoolId.wrap(poolId));
        require(sqrtP != 0, "pool not initialized");
    }
}

interface ICLSlot0 {
    function getSlot0(bytes32 id) external view returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee);
}

/// @notice Reads a PancakeSwap Infinity CL pool's tick (for LeafPoolTwapOracle only).
contract LeafInfinitySpotReader is ISpotReader {
    ICLSlot0 public immutable clPoolManager;

    constructor(address cl) {
        clPoolManager = ICLSlot0(cl);
    }

    function spotTick(bytes32 poolId) external view returns (int24 tick) {
        uint160 sqrtP;
        (sqrtP, tick,,) = clPoolManager.getSlot0(poolId);
        require(sqrtP != 0, "pool not initialized");
    }
}
