// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {ParamWots} from "./ParamWots.sol";
import {HarnessW4, HarnessW16, HarnessW256} from "./VariantHarness.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LeafSigner, Keys} from "../utils/LeafSigner.sol";
import {VerifierHarness} from "../utils/Harness.sol";
import {MockERC20} from "../utils/Mocks.sol";
import {LeafVault} from "../../src/LeafVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @notice The parameter study behind GAS.md. Run: forge test --match-contract Gas -vv
contract GasStudyTest is Test {
    ParamWots internal pw;
    uint256 internal constant SAMPLES = 32;

    function setUp() public {
        pw = new ParamWots();
    }

    function _calldataGas(bytes memory b) internal pure returns (uint256 g) {
        for (uint256 i; i < b.length; ++i) {
            g += b[i] == 0 ? 4 : 16;
        }
    }

    function _path(uint256 n, uint256 k) internal pure returns (bytes memory path) {
        path = new bytes(12 * n + 32); // room for the last word's tail
        for (uint256 h; h < 12; ++h) {
            bytes32 r = keccak256(abi.encode("path", k, h));
            assembly ("memory-safe") {
                mstore(add(add(path, 0x20), mul(h, n)), r)
            }
        }
        assembly ("memory-safe") {
            mstore(path, mul(12, n))
        }
    }

    struct S {
        bytes32 digest;
        bytes32 pubSeed;
        uint256 idx;
        bytes sig;
        bytes32 leaf;
        bytes path;
        bytes32 expect;
    }

    function _prep(uint256 n, uint256 logw, uint256 k) internal view returns (S memory t) {
        t.digest = keccak256(abi.encode("digest", n, logw, k));
        t.pubSeed = keccak256(abi.encode("pub", k));
        t.idx = uint256(keccak256(abi.encode("idx", k))) % 4096;
        (t.sig, t.leaf) = pw.keygenSign(n, logw, keccak256(abi.encode("seed", k)), t.pubSeed, t.idx, t.digest);
        t.path = _path(n, k);
        t.expect = pw.merkle(n, t.leaf, t.idx, t.path, t.pubSeed);
    }

    function _sample(uint256 n, uint256 logw, uint256 k) internal returns (uint256 g, uint256 cdGas, uint256 cdBytes) {
        S memory t = _prep(n, logw, k);
        // Encode first, so the measurement is the call alone (no caller-side memory growth).
        bytes memory data = abi.encodeCall(pw.recoverRoot, (n, logw, t.sig, t.path, t.digest, t.pubSeed, t.idx));
        address target = address(pw);
        uint256 g0 = gasleft();
        (bool ok, bytes memory ret) = target.staticcall(data);
        g = g0 - gasleft();
        require(ok);
        bytes32 got = abi.decode(ret, (bytes32));
        assertEq(got, t.expect, "param verifier recovers the signed root");
        cdGas = _calldataGas(bytes.concat(t.sig, t.path));
        cdBytes = t.sig.length + t.path.length;
    }

    function _study(uint256 n, uint256 logw) internal {
        ParamWots.P memory p = pw.params(n, logw);
        uint256 total;
        uint256 worst;
        uint256 best = type(uint256).max;
        uint256 cdGas;
        uint256 cdBytes;
        for (uint256 k; k < SAMPLES; ++k) {
            (uint256 g, uint256 cg, uint256 cb) = _sample(n, logw, k);
            total += g;
            if (g > worst) worst = g;
            if (g < best) best = g;
            cdGas += cg;
            cdBytes = cb;
        }
        console2.log("n / log2(w) / chains:", n, logw, p.len1 + p.len2);
        console2.log("  verify gas  mean / min / max:", total / SAMPLES, best, worst);
        console2.log("  sig+path calldata bytes / mean calldata gas:", cdBytes, cdGas / SAMPLES);
    }

    /// @notice The production verifier built for w = 4, 16 and 256 (n = 32), measured on real calldata.
    function _real(address harness, bytes4 sel, uint256 logw) internal {
        uint256 total;
        uint256 worst;
        uint256 best = type(uint256).max;
        uint256 cdGas;
        uint256 cdBytes;
        for (uint256 k; k < SAMPLES; ++k) {
            S memory t = _prep(32, logw, k);
            bytes memory data = abi.encodePacked(sel, t.sig, t.digest, t.pubSeed, t.idx, t.path);
            uint256 g0 = gasleft();
            (bool ok, bytes memory ret) = harness.staticcall(data);
            uint256 g = g0 - gasleft();
            require(ok, "harness");
            assertEq(abi.decode(ret, (bytes32)), t.expect, "variant recovers the signed root");
            total += g;
            if (g > worst) worst = g;
            if (g < best) best = g;
            cdGas += _calldataGas(bytes.concat(t.sig, t.path));
            cdBytes = t.sig.length + t.path.length;
        }
        console2.log("REAL n=32 log2(w):", logw);
        console2.log("  verify gas  mean / min / max:", total / SAMPLES, best, worst);
        console2.log("  sig+path calldata bytes / mean calldata gas:", cdBytes, cdGas / SAMPLES);
    }

    function test_gas_realVariants() public {
        _real(address(new HarnessW4()), HarnessW4.root.selector, 2);
        _real(address(new HarnessW16()), HarnessW16.root.selector, 4);
        _real(address(new HarnessW256()), HarnessW256.root.selector, 8);
    }

    /// @notice The parameterised model (slower per call, see GAS.md), used for the n = 24 rows and their n = 32 twins.
    function test_gas_paramStudy() public {
        _study(32, 4);
        _study(32, 8);
        _study(24, 4);
        _study(24, 8);
    }
}

/// @notice Gas of the real contracts (n = 32, w = 16). Numbers in GAS.md come from the anvil rehearsal receipts,
///         which include the 21,000 base and calldata; these in-EVM figures are the execution part only.
contract GasVaultTest is BaseTest {
    VerifierHarness internal h;

    function setUp() public override {
        super.setUp();
        h = new VerifierHarness();
    }

    function test_gas_verifierOnly() public {
        uint256 total;
        uint256 worst;
        for (uint256 k; k < 32; ++k) {
            bytes32 d = keccak256(abi.encode(k));
            bytes32[67] memory sig = LeafSigner.sign(mainKeys, 0, d);
            bytes32[12] memory p = paths[0][0][0];
            bytes memory data = abi.encodeCall(h.verify, (sig, d, 0, p, firstRoot, salt, 0, 0));
            address target = address(h);
            uint256 g0 = gasleft();
            (bool ok, bytes memory ret) = target.staticcall(data);
            uint256 g = g0 - gasleft();
            assertTrue(ok && abi.decode(ret, (bool)));
            total += g;
            if (g > worst) worst = g;
        }
        console2.log("LeafVerifier.verify mean / max:", total / 32, worst);
    }

    function test_gas_vaultActions() public {
        vm.txGasPrice(1 gwei);
        // Warm the recipient so the number is a transfer to an existing account.
        vm.deal(bob, 1);
        uint256 g0 = gasleft();
        _exec(vault, mainKeys, 0, _calls1(bob, 1 ether, ""), 0.01 ether);
        console2.log("execute native (incl. signing in test, see rehearsal for receipts):", g0 - gasleft());
    }
}
