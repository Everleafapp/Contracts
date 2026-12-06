// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LeafVault} from "../../src/LeafVault.sol";
import {LeafVaultFactory} from "../../src/LeafVaultFactory.sol";
import {LeafSigner, Keys} from "../utils/LeafSigner.sol";
import {VerifierHarness} from "../utils/Harness.sol";

/// @notice Cross-checks the verifier, the vault's digests and the Solidity test signer against model/leaf.py, an
///         independent Python implementation. Needs ffi, so it runs only with
///         LEAF_DIFF=true FOUNDRY_PROFILE=diff forge test --match-contract Differential
contract DifferentialTest is Test {
    VerifierHarness internal h;
    LeafVaultFactory internal factory;

    function setUp() public {
        if (!vm.envOr("LEAF_DIFF", false)) {
            vm.skip(true);
            return;
        }
        h = new VerifierHarness();
        factory = new LeafVaultFactory();
    }

    function _py(string[] memory args) internal returns (bytes memory) {
        string[] memory cmd = new string[](args.length + 2);
        cmd[0] = "python3";
        cmd[1] = "model/leaf.py";
        for (uint256 i; i < args.length; ++i) {
            cmd[i + 2] = args[i];
        }
        return vm.ffi(cmd);
    }

    function _s(bytes32 x) internal pure returns (string memory) {
        return vm.toString(x);
    }

    function _u(uint256 x) internal pure returns (string memory) {
        return vm.toString(x);
    }

    /// Python signs, the contract verifies (recovers the Python leaf), and the Solidity signer agrees word for word.
    function testFuzz_diff_signAndRecover(
        bytes32 seed,
        bytes32 pubSeed,
        bool guardian,
        uint32 epoch,
        uint256 leaf,
        bytes32 digest
    ) public {
        leaf = bound(leaf, 0, 4095);
        uint256 kind = guardian ? 1 : 0;
        string[] memory a = new string[](7);
        a[0] = "sign";
        a[1] = _s(seed);
        a[2] = _s(pubSeed);
        a[3] = _u(kind);
        a[4] = _u(epoch);
        a[5] = _u(leaf);
        a[6] = _s(digest);
        bytes32[67] memory sig = abi.decode(_py(a), (bytes32[67]));
        a[0] = "leaf";
        string[] memory b = new string[](6);
        for (uint256 i; i < 6; ++i) {
            b[i] = a[i];
        }
        bytes32 pyLeaf = abi.decode(_py(b), (bytes32));

        assertEq(h.leafFromSig(sig, digest, pubSeed, kind, epoch, leaf), pyLeaf, "contract recovers the Python leaf");
        Keys memory k = Keys({seed: seed, pubSeed: pubSeed, kind: kind, epoch: epoch});
        bytes32[67] memory mine = LeafSigner.sign(k, leaf, digest);
        for (uint256 i; i < 67; ++i) {
            assertEq(mine[i], sig[i], "Solidity signer == Python signer");
        }
    }

    /// The contract and Python recover the same leaf from arbitrary (mostly invalid) signatures.
    function testFuzz_diff_recoverArbitrary(bytes32 r, bytes32 pubSeed, uint32 epoch, uint256 leaf, bytes32 digest)
        public
    {
        leaf = bound(leaf, 0, 4095);
        bytes32[67] memory sig;
        string[] memory a = new string[](6 + 67);
        a[0] = "verify";
        a[1] = _s(pubSeed);
        a[2] = "0";
        a[3] = _u(epoch);
        a[4] = _u(leaf);
        a[5] = _s(digest);
        for (uint256 i; i < 67; ++i) {
            sig[i] = keccak256(abi.encode(r, i));
            a[6 + i] = _s(sig[i]);
        }
        assertEq(h.leafFromSig(sig, digest, pubSeed, 0, epoch, leaf), abi.decode(_py(a), (bytes32)));
    }

    /// Merkle: Python builds a (sparse) tree and the auth path; the contract hashes the path to the same root.
    function testFuzz_diff_merkle(bytes32 seed, bytes32 pubSeed, uint8 kind, uint32 epoch, uint256 leaf) public {
        leaf = bound(leaf, 0, 4095);
        kind = kind % 2;
        string[] memory a = new string[](6);
        a[0] = "sparse";
        a[1] = _s(seed);
        a[2] = _s(pubSeed);
        a[3] = _u(kind);
        a[4] = _u(epoch);
        a[5] = _u(leaf);
        bytes memory out = _py(a);
        (bytes32 root, bytes32[12] memory path) = abi.decode(out, (bytes32, bytes32[12]));
        bytes32 lf = LeafSigner.leafHash(Keys({seed: seed, pubSeed: pubSeed, kind: kind, epoch: epoch}), leaf);
        assertEq(h.rootFromPath(lf, leaf, path, pubSeed, kind, epoch), root);
    }

    /// Merkle on arbitrary paths: contract == Python for any leaf, index and siblings.
    function testFuzz_diff_rootFromPath(bytes32 lf, uint256 leaf, bytes32 pubSeed, uint8 kind, uint32 epoch, bytes32 r)
        public
    {
        leaf = bound(leaf, 0, 4095);
        bytes32[12] memory path;
        string[] memory a = new string[](6 + 12);
        a[0] = "root";
        a[1] = _s(lf);
        a[2] = _u(leaf);
        a[3] = _s(pubSeed);
        a[4] = _u(kind);
        a[5] = _u(epoch);
        for (uint256 i; i < 12; ++i) {
            path[i] = keccak256(abi.encode(r, i));
            a[6 + i] = _s(path[i]);
        }
        assertEq(h.rootFromPath(lf, leaf, path, pubSeed, kind, epoch), abi.decode(_py(a), (bytes32)));
    }

    /// The vault's call hashing and both digests equal Python's, on a real clone at its real address.
    function testFuzz_diff_digests(
        bytes32 root,
        bytes32 salt,
        uint64 chainId,
        address t1,
        uint256 v1,
        bytes memory d1,
        uint256 leaf,
        uint256 fee,
        uint256 deadline
    ) public {
        vm.assume(root != bytes32(0) && chainId != 0);
        leaf = bound(leaf, 0, 4095);
        vm.chainId(chainId);
        LeafVault v = LeafVault(payable(factory.deploy(root, salt)));
        LeafVault.Call[] memory c = new LeafVault.Call[](2);
        c[0] = LeafVault.Call(t1, v1, d1);
        c[1] = LeafVault.Call(address(uint160(uint256(root))), uint256(salt), "");
        bytes32 ch = _pyCallsHash(c);
        assertEq(v.hashCalls(c), ch, "callsHash");
        _checkDigests(v, c, ch, leaf, fee, deadline);
    }

    function _pyCallsHash(LeafVault.Call[] memory c) internal returns (bytes32) {
        string[] memory a = new string[](2 + 3 * c.length);
        a[0] = "callshash";
        a[1] = _u(c.length);
        for (uint256 i; i < c.length; ++i) {
            a[2 + 3 * i] = vm.toString(c[i].target);
            a[3 + 3 * i] = _u(c[i].value);
            a[4 + 3 * i] = vm.toString(c[i].data);
        }
        return abi.decode(_py(a), (bytes32));
    }

    function _checkDigests(
        LeafVault v,
        LeafVault.Call[] memory c,
        bytes32 ch,
        uint256 leaf,
        uint256 fee,
        uint256 deadline
    ) internal {
        string[] memory e = new string[](8);
        e[0] = "execdigest";
        e[1] = _u(block.chainid);
        e[2] = vm.toString(address(v));
        e[3] = "0";
        e[4] = _u(leaf);
        e[5] = _s(ch);
        e[6] = _u(fee);
        e[7] = _u(deadline);
        assertEq(v.executeDigest(leaf, c, fee, deadline), abi.decode(_py(e), (bytes32)), "execute digest");
        e[0] = "recoverdigest";
        e[3] = "1";
        assertEq(v.recoverDigest(1, leaf, ch, fee, deadline), abi.decode(_py(e), (bytes32)), "recover digest");
    }

    function test_diff_pubSeed() public {
        string[] memory a = new string[](2);
        a[0] = "pubseed";
        a[1] = _s(keccak256("x"));
        assertEq(abi.decode(_py(a), (bytes32)), LeafSigner.pubSeedOf(keccak256("x")));
    }
}
