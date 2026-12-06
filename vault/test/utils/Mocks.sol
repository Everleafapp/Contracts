// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";

contract MockERC20 is ERC20 {
    constructor() ERC20("Mock", "MOCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockERC721 is ERC721 {
    constructor() ERC721("Mock NFT", "MNFT") {}

    function mint(address to, uint256 id) external {
        _safeMint(to, id);
    }
}

contract MockERC1155 is ERC1155 {
    constructor() ERC1155("") {}

    function mint(address to, uint256 id, uint256 amount) external {
        _mint(to, id, amount, "");
    }

    function mintBatch(address to, uint256[] memory ids, uint256[] memory amounts) external {
        _mintBatch(to, ids, amounts, "");
    }
}

/// @notice Reverts with a recognisable reason.
contract Reverter {
    error Nope(uint256 code);

    function boom() external pure {
        revert Nope(42);
    }
}

/// @notice A relayer contract that refuses payment.
contract RejectingRelayer {
    receive() external payable {
        revert("no thanks");
    }

    function relay(address target, bytes calldata data) external {
        (bool ok, bytes memory ret) = target.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }
}

/// @notice Calls back into the vault when it is called (as a call target) or paid (as a relayer).
contract Reentrant {
    address public target;
    bytes public payload;
    bool public tried;
    bool public succeeded;
    bytes public lastError;

    function arm(address t, bytes calldata p) external {
        target = t;
        payload = p;
    }

    function relay(address v, bytes calldata data) external {
        (bool ok, bytes memory ret) = v.call(data);
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    function poke() external payable {
        _reenter();
    }

    receive() external payable {
        _reenter();
    }

    function _reenter() internal {
        if (tried || target == address(0)) return;
        tried = true;
        (bool ok, bytes memory ret) = target.call(payload);
        succeeded = ok;
        lastError = ret;
    }
}
