// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {VerifierHarness} from "../utils/Harness.sol";
import {HarnessW16} from "./VariantHarness.sol";

/// @notice Calibration: gas of one chain step and the fixed part, from an all-0xff digest (45 steps) and an all-zero
///         digest (990 steps).
contract StepTest is Test {
    function test_gas_stepCalibration() public {
        VerifierHarness h = new VerifierHarness();
        HarnessW16 h16 = new HarnessW16();
        bytes32[67] memory sig;
        bytes32[12] memory path;
        uint256[4] memory g;
        bytes32[2] memory ds = [bytes32(type(uint256).max), bytes32(0)];
        for (uint256 j; j < 2; ++j) {
            bytes memory a = abi.encodeCall(h.leafFromSig, (sig, ds[j], bytes32(0), 0, 0, 0));
            bytes memory b = abi.encodeCall(h16.root, (sig, ds[j], bytes32(0), 0, path));
            address ta = address(h);
            address tb = address(h16);
            uint256 g0 = gasleft();
            (bool ok,) = ta.staticcall(a);
            g[j] = g0 - gasleft();
            g0 = gasleft();
            (bool ok2,) = tb.staticcall(b);
            g[2 + j] = g0 - gasleft();
            require(ok && ok2);
        }
        console2.log("leafFromSig: 45 steps / 990 steps:", g[0], g[1]);
        console2.log("leaf + 12-level path: 45 steps / 990 steps:", g[2], g[3]);
        console2.log("gas per chain step x100:", (g[1] - g[0]) * 100 / 945);
    }
}
