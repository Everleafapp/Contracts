// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice A price source that values a token in one base currency. Implementations must be manipulation-resistant
///         (a time-weighted average, or a value an admin sets): never a pool's spot price.
interface IPriceSource {
    /// @notice The value of `amount` of `token`, in base-currency units.
    function toBase(address token, uint256 amount) external view returns (uint256);
    /// @notice How much `token` is worth `baseAmount` of the base currency.
    function fromBase(address token, uint256 baseAmount) external view returns (uint256);
}
