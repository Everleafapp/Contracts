// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IPriceSource} from "../../src/interfaces/IPriceSource.sol";
import {ISwapAdapter} from "../../src/interfaces/ISwapAdapter.sol";
import {ISpotReader} from "../../src/interfaces/ISpotReader.sol";

contract MockToken is ERC20 {
    constructor(string memory n) ERC20(n, n) {}

    function mint(address to, uint256 a) external {
        _mint(to, a);
    }
}

/// @notice Price per raw token unit in base, scaled 1e18. Settable: tests move it.
contract MockPriceSource is IPriceSource {
    mapping(address => uint256) public price;

    function set(address t, uint256 p) external {
        price[t] = p;
    }

    function toBase(address t, uint256 a) external view returns (uint256) {
        require(price[t] != 0, "no price");
        return Math.mulDiv(a, price[t], 1e18);
    }

    function fromBase(address t, uint256 b) external view returns (uint256) {
        require(price[t] != 0, "no price");
        return Math.mulDiv(b, 1e18, price[t], Math.Rounding.Ceil);
    }
}

/// @notice A venue that fills at the price source's price minus `haircutBps` (a sandwich or a bad route), from its
///         own inventory. Modes simulate a malicious adapter an admin listed by mistake.
contract MockAdapter is ISwapAdapter {
    MockPriceSource public ps;
    address public base;
    uint256 public haircutBps;
    uint8 public mode; // 0 honest, 1 send output elsewhere, 2 reenter trade, 3 pull more than approved, 4 keep input partly
    address public thief;
    bytes public reenterData;
    address public reenterTarget;

    constructor(MockPriceSource ps_, address base_) {
        ps = ps_;
        base = base_;
    }

    function setHaircut(uint256 bps) external {
        haircutBps = bps;
    }

    function setMode(uint8 m, address thief_) external {
        mode = m;
        thief = thief_;
    }

    function setReenter(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function _value(address t, uint256 a) internal view returns (uint256) {
        return t == base ? a : ps.toBase(t, a);
    }

    function _amountFor(address t, uint256 v) internal view returns (uint256) {
        return t == base ? v : ps.fromBase(t, v) - (ps.fromBase(t, v) > 0 ? 1 : 0);
    }

    function swap(address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut, bytes calldata)
        external
        returns (uint256 out)
    {
        if (mode == 2) {
            (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
        uint256 pull = mode == 3 ? amountIn + 1 : amountIn;
        IERC20(tokenIn).transferFrom(msg.sender, address(this), pull);
        uint256 v = _value(tokenIn, amountIn) * (10_000 - haircutBps) / 10_000;
        out = _amountFor(tokenOut, v);
        require(out >= minOut, "minOut");
        if (mode == 1) {
            IERC20(tokenOut).transfer(thief, out);
            return out;
        }
        if (mode == 4) {
            // pays the full output but sends part of it to the thief
            IERC20(tokenOut).transfer(thief, out / 100);
            IERC20(tokenOut).transfer(msg.sender, out - out / 100);
            return out;
        }
        IERC20(tokenOut).transfer(msg.sender, out);
    }
}

contract MockSpotReader is ISpotReader {
    int24 public tick;

    function set(int24 t) external {
        tick = t;
    }

    function spotTick(bytes32) external view returns (int24) {
        return tick;
    }
}
