// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

interface IPermit2Like {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}
