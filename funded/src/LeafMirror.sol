// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {INttToken} from "ntt/interfaces/INttToken.sol";

/// @title LeafMirror
/// @notice LEAF on an EVM chain. Every LEAF here is backed 1:1 by LEAF locked on Solana: the only account that can
///         create or destroy it is this chain's Wormhole NTT manager (burn-and-mint spoke), fixed at deploy.
///         Plain ERC-20: 18 decimals, hard cap 1,000,000,000 LEAF, no owner, no owner mint, no tax, no blacklist,
///         no pause, no upgrade.
/// @dev Implements INttToken exactly (mint, burn, setMinter, its errors and event). `setMinter` exists only to keep
///      the interface whole: the minter can never change, so it always reverts.
contract LeafMirror is ERC20, INttToken {
    /// @notice The total LEAF supply across every chain. No chain can ever hold more.
    uint256 public constant MAX_SUPPLY = 1_000_000_000e18;

    /// @notice The NTT manager of this chain. The only address that can mint or burn.
    address public immutable minter;

    /// @notice A mint would take the supply over MAX_SUPPLY.
    error CapExceeded(uint256 supply, uint256 amount);
    /// @notice The minter is fixed at deploy.
    error MinterIsFixed();

    constructor(address minter_) ERC20("LEAF", "LEAF") {
        if (minter_ == address(0)) revert InvalidMinterZeroAddress();
        minter = minter_;
        emit NewMinter(address(0), minter_);
    }

    modifier onlyMinter() {
        if (msg.sender != minter) revert CallerNotMinter(msg.sender);
        _;
    }

    /// @inheritdoc INttToken
    /// @dev Called by the NTT manager when LEAF arrives from another chain.
    function mint(address account, uint256 amount) external onlyMinter {
        uint256 supply = totalSupply();
        if (amount > MAX_SUPPLY - supply) revert CapExceeded(supply, amount);
        _mint(account, amount);
    }

    /// @inheritdoc INttToken
    /// @dev Burns from the minter's own balance: the NTT manager first pulls the sender's LEAF, then burns it.
    function burn(uint256 amount) external onlyMinter {
        uint256 balance = balanceOf(msg.sender);
        if (balance < amount) revert InsufficientBalance(balance, amount);
        _burn(msg.sender, amount);
    }

    /// @inheritdoc INttToken
    function setMinter(address) external pure {
        revert MinterIsFixed();
    }
}
