// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

interface IPositionManagerLike {
    function modifyLiquidities(bytes calldata unlockData, uint256 deadline) external payable;
}

interface IERC721Like {
    function ownerOf(uint256 id) external view returns (address);
}

/// @title LeafLpLocker
/// @notice Holds the LEAF pools' LP position NFTs (Uniswap v4 PositionManager and PancakeSwap Infinity
///         CLPositionManager) for good. It has no function that removes liquidity or moves an NFT out: the only
///         thing it can do is collect the trading fees a position earned and send them to the fee recipient.
contract LeafLpLocker is Ownable2Step {
    // Same action codes in v4-periphery Actions and infinity-periphery Actions.
    uint8 internal constant DECREASE_LIQUIDITY = 0x01;
    uint8 internal constant TAKE_PAIR = 0x11;

    address public feeRecipient;

    event FeeRecipientSet(address recipient);
    event FeesCollected(address indexed positionManager, uint256 indexed tokenId, address currency0, address currency1, address to);

    error NotHeld();
    error ZeroAddress();

    constructor(address owner_, address feeRecipient_) Ownable(owner_) {
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        feeRecipient = feeRecipient_;
    }

    function setFeeRecipient(address r) external onlyOwner {
        if (r == address(0)) revert ZeroAddress();
        feeRecipient = r;
        emit FeeRecipientSet(r);
    }

    /// @notice Accepts position NFTs sent with safeTransferFrom (mints go straight to this address).
    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return this.onERC721Received.selector;
    }

    /// @notice Collects a position's fees: a zero-liquidity decrease, then both currencies to the fee recipient.
    ///         Anyone may call it; the money only ever goes to `feeRecipient`.
    function collectFees(address positionManager, uint256 tokenId, address currency0, address currency1) external {
        if (IERC721Like(positionManager).ownerOf(tokenId) != address(this)) revert NotHeld();
        bytes memory actions = abi.encodePacked(DECREASE_LIQUIDITY, TAKE_PAIR);
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(tokenId, uint256(0), uint128(0), uint128(0), bytes(""));
        params[1] = abi.encode(currency0, currency1, feeRecipient);
        IPositionManagerLike(positionManager).modifyLiquidities(abi.encode(actions, params), block.timestamp);
        emit FeesCollected(positionManager, tokenId, currency0, currency1, feeRecipient);
    }
}
