// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

/// @notice Turns the price an admin types ("1 LEAF = x quote", from the pump.fun pool) into a pool's sqrtPriceX96.
library SqrtPrice {
    error PriceOutOfRange();

    /// @param leafPriceE18 quote per 1 whole LEAF, scaled by 1e18 (e.g. 0.000002 ETH = 2e12)
    /// @param leafIsCurrency0 LEAF's side of the pool (native is always currency0; ERC-20 pairs sort by address)
    /// @param leafDecimals 18 for LeafMirror
    /// @param quoteDecimals the quote token's decimals (native 18, USDC 6 on most chains, 18 on BNB Chain)
    function fromPrice(uint256 leafPriceE18, bool leafIsCurrency0, uint8 leafDecimals, uint8 quoteDecimals)
        internal
        pure
        returns (uint160 sqrtPriceX96)
    {
        if (leafPriceE18 == 0) revert PriceOutOfRange();
        // raw quote per raw LEAF = leafPriceE18 * 10^qd / (1e18 * 10^ld)
        uint256 num = leafPriceE18 * 10 ** quoteDecimals;
        uint256 den = 1e18 * 10 ** leafDecimals;
        // price1per0 = num/den if LEAF is currency0, else den/num
        (uint256 n, uint256 d) = leafIsCurrency0 ? (num, den) : (den, num);
        uint256 s;
        if (n / d < (1 << 64)) {
            s = Math.sqrt(Math.mulDiv(n, 1 << 192, d));
        } else {
            // large prices: one fewer bit of headroom needed (sqrt(x * 2^128) * 2^32 = sqrt(x) * 2^96)
            s = Math.sqrt(Math.mulDiv(n, 1 << 128, d)) << 32;
        }
        if (s < TickMath.MIN_SQRT_PRICE || s >= TickMath.MAX_SQRT_PRICE) revert PriceOutOfRange();
        sqrtPriceX96 = uint160(s);
    }
}
