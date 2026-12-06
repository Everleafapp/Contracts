// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPriceSource} from "../interfaces/IPriceSource.sol";

/// @title LeafFixedPriceOracle
/// @notice The admin-set price adapter: for tokens without a deep enough pool yet (or as a fallback). Prices are
///         raw base units per raw token unit, scaled by 1e18, and expire after `maxAge` so a forgotten price stops
///         being served instead of drifting from the market.
contract LeafFixedPriceOracle is IPriceSource, Ownable2Step {
    struct Price {
        uint256 priceE18;
        uint64 updatedAt;
        uint64 maxAge;
    }

    mapping(address token => Price) public prices;

    event PriceSet(address indexed token, uint256 priceE18, uint64 maxAge);

    error NoPrice(address token);
    error Expired(address token, uint256 age);

    constructor(address owner_) Ownable(owner_) {}

    function setPrice(address token, uint256 priceE18, uint64 maxAge) external onlyOwner {
        prices[token] = Price(priceE18, uint64(block.timestamp), maxAge);
        emit PriceSet(token, priceE18, maxAge);
    }

    function _price(address token) internal view returns (uint256) {
        Price memory p = prices[token];
        if (p.priceE18 == 0) revert NoPrice(token);
        uint256 age = block.timestamp - p.updatedAt;
        if (age > p.maxAge) revert Expired(token, age);
        return p.priceE18;
    }

    function toBase(address token, uint256 amount) external view returns (uint256) {
        return Math.mulDiv(amount, _price(token), 1e18);
    }

    /// @dev Rounds up: a base amount is never covered by fewer tokens than it is worth.
    function fromBase(address token, uint256 baseAmount) external view returns (uint256) {
        return Math.mulDiv(baseAmount, 1e18, _price(token), Math.Rounding.Ceil);
    }
}
