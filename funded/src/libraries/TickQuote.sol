// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {FullMath} from "v4-core/src/libraries/FullMath.sol";

/// @notice Converts an amount at a tick, the way Uniswap's OracleLibrary.getQuoteAtTick does (same maths for v4 and
///         PancakeSwap Infinity CL: price = 1.0001^tick, currency1 per currency0).
library TickQuote {
    /// @param fromIsCurrency0 true when `amount` is in currency0 and the answer in currency1.
    function quote(int24 tick, uint256 amount, bool fromIsCurrency0) internal pure returns (uint256) {
        uint160 sqrtP = TickMath.getSqrtPriceAtTick(tick);
        if (sqrtP <= type(uint128).max) {
            uint256 ratioX192 = uint256(sqrtP) * sqrtP;
            return fromIsCurrency0
                ? FullMath.mulDiv(ratioX192, amount, 1 << 192)
                : FullMath.mulDiv(1 << 192, amount, ratioX192);
        }
        uint256 ratioX128 = FullMath.mulDiv(sqrtP, sqrtP, 1 << 64);
        return fromIsCurrency0
            ? FullMath.mulDiv(ratioX128, amount, 1 << 128)
            : FullMath.mulDiv(1 << 128, amount, ratioX128);
    }
}
