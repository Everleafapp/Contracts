// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {BaseTest} from "../utils/BaseTest.sol";
import {LeafSigner, Keys} from "../utils/LeafSigner.sol";
import {VerifierHarness} from "../utils/Harness.sol";
import {LeafVault} from "../../src/LeafVault.sol";

contract LeafFuzzTest is BaseTest {
    VerifierHarness internal h;

    function setUp() public override {
        super.setUp();
        h = new VerifierHarness();
    }

    function _realLeaf(uint256 sel) internal pure returns (uint256) {
        uint256[] memory r = _defaultLeaves();
        return r[sel % r.length];
    }

    // ------------------------------------------------------------------ verifier

    function testFuzz_verifier_signVerify(bytes32 digest, uint256 sel) public view {
        uint256 leaf = _realLeaf(sel);
        bytes32[67] memory sig = LeafSigner.sign(mainKeys, leaf, digest);
        assertTrue(h.verify(sig, digest, leaf, paths[0][0][leaf], firstRoot, salt, 0, 0));
    }

    function testFuzz_verifier_otherDigestFails(bytes32 d1, bytes32 d2, uint256 sel) public view {
        vm.assume(d1 != d2);
        uint256 leaf = _realLeaf(sel);
        bytes32[67] memory sig = LeafSigner.sign(mainKeys, leaf, d1);
        assertFalse(h.verify(sig, d2, leaf, paths[0][0][leaf], firstRoot, salt, 0, 0));
    }

    function testFuzz_verifier_bitFlipFails(bytes32 digest, uint256 word, uint8 bit) public view {
        bytes32[67] memory sig = LeafSigner.sign(mainKeys, 0, digest);
        word = bound(word, 0, 66);
        sig[word] ^= bytes32(uint256(1) << bit);
        assertFalse(h.verify(sig, digest, 0, paths[0][0][0], firstRoot, salt, 0, 0));
    }

    function testFuzz_verifier_pathFlipFails(bytes32 digest, uint256 level, uint8 bit) public view {
        bytes32[67] memory sig = LeafSigner.sign(mainKeys, 1, digest);
        bytes32[12] memory p = paths[0][0][1];
        level = bound(level, 0, 11);
        p[level] ^= bytes32(uint256(1) << bit);
        assertFalse(h.verify(sig, digest, 1, p, firstRoot, salt, 0, 0));
    }

    function testFuzz_verifier_wrongIndexKindEpochSeedFails(
        bytes32 digest,
        uint256 idx,
        uint8 kind,
        uint32 ep,
        bytes32 seed
    ) public view {
        bytes32[67] memory sig = LeafSigner.sign(mainKeys, 2, digest);
        bytes32[12] memory p = paths[0][0][2];
        idx = bound(idx, 0, 4095);
        if (idx != 2) assertFalse(h.verify(sig, digest, idx, p, firstRoot, salt, 0, 0), "index");
        if (kind != 0) assertFalse(h.verify(sig, digest, 2, p, firstRoot, salt, kind, 0), "kind");
        if (ep != 0) assertFalse(h.verify(sig, digest, 2, p, firstRoot, salt, 0, ep), "epoch");
        if (seed != salt) assertFalse(h.verify(sig, digest, 2, p, firstRoot, seed, 0, 0), "pubSeed");
        assertFalse(h.verify(sig, digest, 4096 + idx, p, firstRoot, salt, 0, 0), "out of range");
    }

    function testFuzz_digits(bytes32 digest) public view {
        uint256[67] memory a = h.digits(digest);
        uint256[67] memory b = LeafSigner.digits(digest);
        uint256 csum;
        for (uint256 i; i < 67; ++i) {
            assertEq(a[i], b[i]);
            assertLt(a[i], 16);
            if (i < 64) csum += 15 - a[i];
        }
        assertEq(csum, a[64] * 256 + a[65] * 16 + a[66]);
        assertLe(csum, 960);
    }

    // ------------------------------------------------------------------ vault

    function testFuzz_callsHash(address t1, uint256 v1, bytes calldata d1, address t2, uint256 v2) public view {
        LeafVault.Call[] memory c = new LeafVault.Call[](2);
        c[0] = LeafVault.Call(t1, v1, d1);
        c[1] = LeafVault.Call(t2, v2, "");
        assertEq(vault.hashCalls(c), _callsHash(c));
    }

    function testFuzz_execute_native(uint96 amount, uint256 sel, address to) public {
        vm.assume(to.code.length == 0 && uint160(to) > 0xffff && to != address(vault));
        amount = uint96(bound(amount, 0, 100 ether));
        uint256 leaf = _realLeaf(sel % 11); // the first 11 real leaves are normal ones (0..7, 100, 4078, 4079)
        uint256 before = to.balance;
        _execMain(leaf, _calls1(to, amount, ""));
        assertEq(to.balance, before + amount);
        assertEq(address(vault).balance, 100 ether - amount);
        assertEq(vault.nextLeaf(), leaf + 1);
    }

    function testFuzz_tamperedAmountFails(uint96 signedAmt, uint96 sentAmt) public {
        vm.assume(signedAmt != sentAmt);
        LeafVault.Call[] memory s = _calls1(bob, signedAmt, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, s, 0, DEADLINE);
        bytes32[12] memory p = paths[0][0][0];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, _calls1(bob, sentAmt, ""), 0, DEADLINE);
    }

    function testFuzz_relayFee(uint64 gasPrice, uint96 cap) public {
        cap = uint96(bound(cap, 0, 1 ether));
        vm.txGasPrice(gasPrice);
        uint256 vb = address(vault).balance;
        LeafVault.Call[] memory c = _calls1(bob, 1 ether, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, c, cap, DEADLINE);
        bytes32[12] memory p = paths[0][0][0];
        bytes memory data = abi.encodeCall(LeafVault.execute, (sig, 0, p, c, cap, DEADLINE));
        vm.prank(relayer, relayer);
        uint256 g0 = gasleft();
        vault.execute(sig, 0, p, c, cap, DEADLINE);
        uint256 measured = g0 - gasleft();
        uint256 fee = relayer.balance;
        assertLe(fee, cap, "fee <= cap");
        assertEq(address(vault).balance, vb - 1 ether - fee);
        if (cap == 0 || gasPrice == 0) assertEq(fee, 0);
        if (fee < cap && gasPrice > 0) {
            // Uncapped: the refund is the call's own gas plus base, calldata and the after-measurement work.
            uint256 paidGas = fee / gasPrice;
            assertGe(paidGas, measured + 21_000, "covers the call and the base cost");
            assertLe(paidGas, measured + 21_000 + 16 * data.length + 15_000, "no more than an upper bound");
        }
    }

    /// forge-config: deep.fuzz.runs = 5000
    function testFuzz_skipForward(uint256 i, uint256 j, uint256 k) public {
        i = bound(i, 0, 4077);
        j = bound(j, i + 1, 4078);
        k = bound(k, 0, j);
        Keys memory key = Keys({seed: keccak256(abi.encode(i, j)), pubSeed: keccak256("fz"), kind: 0, epoch: 0});
        uint256[] memory real = new uint256[](3);
        real[0] = i;
        real[1] = j;
        real[2] = k == i || k == j ? 4079 : k;
        bytes32[] memory nodes = LeafSigner.tree(key, real);
        LeafVault v = LeafVault(payable(factory.deploy(LeafSigner.root(nodes), key.pubSeed)));
        vm.deal(address(v), 1 ether);
        LeafVault.Call[] memory c = _calls1(bob, 1, "");
        v.execute(
            LeafSigner.sign(key, i, _execDigest(address(v), 0, i, c, 0, DEADLINE)),
            i,
            LeafSigner.path(nodes, i),
            c,
            0,
            DEADLINE
        );
        v.execute(
            LeafSigner.sign(key, j, _execDigest(address(v), 0, j, c, 0, DEADLINE)),
            j,
            LeafSigner.path(nodes, j),
            c,
            0,
            DEADLINE
        );
        assertEq(v.nextLeaf(), j + 1);
        // Any leaf at or below j is now refused, whatever its signature.
        bytes32[67] memory sk = LeafSigner.sign(key, k, _execDigest(address(v), 0, k, c, 0, DEADLINE));
        bytes32[12] memory pk = LeafSigner.path(nodes, k);
        vm.expectRevert(LeafVault.LeafUsed.selector);
        v.execute(sk, k, pk, c, 0, DEADLINE);
    }

    function testFuzz_reservedLeafRejectsNonAdminCalls(address target, uint256 value, bytes calldata data, uint256 sel)
        public
    {
        uint256 leaf = 4080 + (sel % 3); // 4080, 4081, 4082 are real reserved leaves
        bool allowed = target == address(vault) && value == 0 && data.length >= 4
            && (bytes4(data[:4]) == LeafVault.setRoot.selector
                || bytes4(data[:4]) == LeafVault.setGuardian.selector
                || bytes4(data[:4]) == LeafVault.cancelRecovery.selector);
        vm.assume(!allowed);
        _expectExecRevert(
            vault,
            mainKeys,
            leaf,
            _calls1(target, value, data),
            0,
            abi.encodeWithSelector(LeafVault.ReservedLeafCall.selector)
        );
    }

    function testFuzz_deadline(uint256 deadline, uint256 nowTs) public {
        nowTs = bound(nowTs, 1, type(uint64).max);
        deadline = bound(deadline, 0, type(uint64).max);
        vm.warp(nowTs);
        LeafVault.Call[] memory c = _calls1(bob, 1, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, c, 0, deadline);
        bytes32[12] memory p = paths[0][0][0];
        if (nowTs > deadline) vm.expectRevert(LeafVault.Expired.selector);
        vault.execute(sig, 0, p, c, 0, deadline);
    }
}
