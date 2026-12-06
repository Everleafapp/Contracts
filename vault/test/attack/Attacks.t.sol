// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LeafSigner, Keys} from "../utils/LeafSigner.sol";
import {MockERC20, Reentrant} from "../utils/Mocks.sol";
import {LeafVault} from "../../src/LeafVault.sol";
import {VerifierHarness} from "../utils/Harness.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

/// @notice Every way we could think of to move funds without a fresh, valid signature for exactly that batch.
contract AttacksTest is BaseTest {
    LeafVault.Call[] internal stored;

    function _sigAndPath(uint256 leaf, LeafVault.Call[] memory calls, uint256 fee, uint256 deadline)
        internal
        view
        returns (bytes32[67] memory sig, bytes32[12] memory p)
    {
        sig = _sign(vault, mainKeys, leaf, calls, fee, deadline);
        p = paths[0][0][leaf];
    }

    // ------------------------------------------------------------------ replay

    function test_attack_reusedLeaf_sameBatch() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0, DEADLINE);
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
        vm.expectRevert(LeafVault.LeafUsed.selector);
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
        assertEq(bob.balance, 1 ether);
    }

    function test_attack_reusedLeaf_otherBatch() public {
        _execMain(0, _calls1(bob, 1 ether, ""));
        // Even a correctly signed second message on leaf 0 (the user's own mistake) is refused on chain.
        _expectExecRevert(
            vault, mainKeys, 0, _calls1(bob, 50 ether, ""), 0, abi.encodeWithSelector(LeafVault.LeafUsed.selector)
        );
    }

    function test_attack_wrongChainId() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        vm.chainId(56);
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0, DEADLINE);
        vm.chainId(99901);
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
    }

    function test_attack_replayAcrossVaults_sameKeys() public {
        // A second vault with the same root but another salt (so another address and public seed).
        LeafVault other = LeafVault(payable(factory.deploy(firstRoot, keccak256("other salt"))));
        vm.deal(address(other), 10 ether);
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0, DEADLINE);
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
        vm.expectRevert(LeafVault.BadSignature.selector);
        other.execute(sig, 0, p, calls, 0, DEADLINE);
    }

    function test_attack_replayAcrossVaults_sameRootAndSeed_otherChainCopy() public {
        // The same (root, salt) on another chain is the same address: chain id keeps the signature apart.
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0, DEADLINE);
        uint256 snap = vm.snapshotState();
        vm.chainId(1);
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
        vm.revertToState(snap);
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
    }

    function test_attack_oldTreeAfterRegrow() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        // Signed (never sent) under epoch 0 for leaf 4...
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(4, calls, 0, DEADLINE);
        uint256[] memory real = new uint256[](1);
        _regrow(vault, mainKeys, 4080, _keys(SEED, 0, 1), real);
        // ...is useless after the regrow even though nextLeaf is back to 0.
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 4, p, calls, 0, DEADLINE);
    }

    function test_attack_reinstallOldRoot_keepsOldLeavesDead() public {
        _execMain(0, _calls1(bob, 1 ether, ""));
        // A batch re-installing the epoch-0 root: it becomes epoch 2's root, and epoch-0 signatures still fail
        // because every key hash is bound to its epoch.
        uint256[] memory real = new uint256[](1);
        Keys memory k1 = _keys(SEED, 0, 1);
        _regrow(vault, mainKeys, 1, k1, real);
        _exec(vault, k1, 0, _selfCall(vault, abi.encodeCall(LeafVault.setRoot, (firstRoot))), 0);
        assertEq(vault.root(), firstRoot);
        assertEq(vault.epoch(), 2);
        _expectExecRevert(
            vault, mainKeys, 2, _calls1(bob, 1 ether, ""), 0, abi.encodeWithSelector(LeafVault.BadSignature.selector)
        );
    }

    // ------------------------------------------------------------------ tampering

    function test_attack_tamperedCalls() public {
        MockERC20 t = new MockERC20();
        t.mint(address(vault), 100e18);
        LeafVault.Call[] memory calls = new LeafVault.Call[](2);
        calls[0] = LeafVault.Call(bob, 1 ether, "");
        calls[1] = LeafVault.Call(address(t), 0, abi.encodeCall(IERC20.transfer, (bob, 1e18)));
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0, DEADLINE);

        LeafVault.Call[] memory bad = new LeafVault.Call[](2);
        // other recipient
        bad[0] = LeafVault.Call(alice, 1 ether, "");
        bad[1] = calls[1];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, bad, 0, DEADLINE);
        // other amount
        bad[0] = LeafVault.Call(bob, 2 ether, "");
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, bad, 0, DEADLINE);
        // other data
        bad[0] = calls[0];
        bad[1] = LeafVault.Call(address(t), 0, abi.encodeCall(IERC20.transfer, (alice, 1e18)));
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, bad, 0, DEADLINE);
        // swapped order
        bad[0] = calls[1];
        bad[1] = calls[0];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, bad, 0, DEADLINE);
        // dropped call
        LeafVault.Call[] memory one = new LeafVault.Call[](1);
        one[0] = calls[0];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, one, 0, DEADLINE);
        // appended call
        LeafVault.Call[] memory three = new LeafVault.Call[](3);
        three[0] = calls[0];
        three[1] = calls[1];
        three[2] = LeafVault.Call(alice, 1 ether, "");
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, three, 0, DEADLINE);
        // the honest batch still works
        vault.execute(sig, 0, p, calls, 0, DEADLINE);
    }

    function test_attack_tamperedFeeDeadlineLeaf() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0.001 ether, DEADLINE);
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, calls, 1 ether, DEADLINE);
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 0, p, calls, 0.001 ether, DEADLINE + 1);
        // Same signature presented as another leaf (with that leaf's real path).
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 1, paths[0][0][1], calls, 0.001 ether, DEADLINE);
    }

    function test_attack_tamperedSignatureWords() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0, DEADLINE);
        for (uint256 i; i < 67; i += 11) {
            bytes32[67] memory s2 = sig;
            s2[i] = s2[i] ^ bytes32(uint256(1));
            vm.expectRevert(LeafVault.BadSignature.selector);
            vault.execute(s2, 0, p, calls, 0, DEADLINE);
        }
        for (uint256 h; h < 12; h += 5) {
            bytes32[12] memory p2 = p;
            p2[h] = keccak256(abi.encode(p2[h]));
            vm.expectRevert(LeafVault.BadSignature.selector);
            vault.execute(sig, 0, p2, calls, 0, DEADLINE);
        }
    }

    /// @notice The classic WOTS forgery: push every chain of an observed signature further along. Without the
    ///         checksum this would sign any digest whose digits are all >= the observed ones (here 0xff..ff). The
    ///         checksum digits of such a digest are lower than the observed ones, so those chains would have to be
    ///         walked backwards, which needs a keccak preimage.
    function test_attack_chainAdvanceForgery() public {
        VerifierHarness h = new VerifierHarness();
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig,) = _sigAndPath(0, calls, 0, DEADLINE);
        bytes32 d = _execDigest(address(vault), 0, 0, calls, 0, DEADLINE);
        bytes32 realLeaf = LeafSigner.leafHash(mainKeys, 0);
        assertEq(h.leafFromSig(sig, d, salt, 0, 0, 0), realLeaf, "honest signature recovers the leaf");

        uint256[67] memory dd = LeafSigner.digits(d);
        bytes32 target = bytes32(type(uint256).max);
        uint256[67] memory td = LeafSigner.digits(target);
        bytes32[67] memory f = sig;
        for (uint256 i; i < 64; ++i) {
            f[i] = LeafSigner.chain(mainKeys, sig[i], dd[i], td[i] - dd[i], 0, i);
        }
        // Message chains now match the target, checksum chains cannot: the forged signature recovers another leaf.
        assertEq(td[64] + td[65] + td[66], 0, "target checksum is zero");
        assertTrue(h.leafFromSig(f, target, salt, 0, 0, 0) != realLeaf, "forgery fails");
    }

    function test_attack_frontRunDeploy() public {
        // An attacker deploys a victim's counterfactual vault first: it is exactly the vault the victim expects.
        Keys memory k = Keys({seed: keccak256("victim"), pubSeed: keccak256("victim salt"), kind: 0, epoch: 0});
        uint256[] memory real = new uint256[](1);
        bytes32[] memory nodes = LeafSigner.tree(k, real);
        bytes32 r = LeafSigner.root(nodes);
        address v = factory.predict(r, k.pubSeed);
        vm.deal(v, 3 ether);
        vm.prank(alice);
        factory.deploy(r, k.pubSeed);
        assertEq(LeafVault(payable(v)).root(), r);
        assertEq(LeafVault(payable(v)).pubSeed(), k.pubSeed);
        // The victim's deploy-and-execute still runs.
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        bytes32[67] memory sig = LeafSigner.sign(k, 0, _execDigest(v, 0, 0, calls, 0, DEADLINE));
        bytes32[12] memory p = LeafSigner.path(nodes, 0);
        factory.deployAndExecute(r, k.pubSeed, sig, 0, p, calls, 0, DEADLINE);
        assertEq(bob.balance, 1 ether);
    }

    function test_attack_frontRunSignedBatch_onlyRedirectsTheFee() public {
        vm.txGasPrice(1 gwei);
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 0.01 ether, DEADLINE);
        address thief = makeAddr("mempool copier");
        vm.prank(thief, thief);
        vault.execute(sig, 0, p, calls, 0.01 ether, DEADLINE);
        // The batch did exactly what was signed; the copier earned the capped gas refund, nothing else.
        assertEq(bob.balance, 1 ether);
        assertLe(thief.balance, 0.01 ether);
        assertEq(address(vault).balance, 99 ether - thief.balance);
    }

    // ------------------------------------------------------------------ reserved leaves

    function test_attack_reservedLeafDrain() public {
        bytes memory err = abi.encodeWithSelector(LeafVault.ReservedLeafCall.selector);
        // A thief holding only the reserved keys (e.g. a leaked backup of the last 16) cannot move funds...
        _expectExecRevert(vault, mainKeys, 4095, _calls1(bob, 1 ether, ""), 0, err);
        // ...nor sneak value out through a self-call.
        _expectExecRevert(
            vault,
            mainKeys,
            4095,
            _calls1(address(vault), 1 ether, abi.encodeCall(LeafVault.setGuardian, (bytes32(0)))),
            0,
            err
        );
        // The fee cap is the only value a reserved leaf can release; it is signed and goes to the relayer.
    }

    function test_attack_reservedRangeIsPerRegion() public {
        // Using normal leaf 4079 must not open the reserved range to transfers, and vice versa.
        _execMain(4079, _calls1(bob, 1, ""));
        _expectExecRevert(
            vault,
            mainKeys,
            4080,
            _calls1(bob, 1 ether, ""),
            0,
            abi.encodeWithSelector(LeafVault.ReservedLeafCall.selector)
        );
    }

    // ------------------------------------------------------------------ guardian timelock

    function _guardian() internal returns (Keys memory g) {
        g = _keys(GSEED, 1, 1);
        uint256[] memory real = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            real[i] = i;
        }
        bytes32 gr = _grow(g, real);
        _exec(vault, mainKeys, 0, _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (gr))), 0);
    }

    function test_attack_guardianTimelockBypass() public {
        Keys memory g = _guardian();
        bytes32 evil = keccak256("thief tree");
        _propose(vault, g, 0, evil, 0);
        // No way to install early: not via executeRecovery...
        vm.expectRevert(LeafVault.RecoveryNotReady.selector);
        vault.executeRecovery();
        // ...not via a signed batch from a guardian key (guardian keys never verify against the main root)...
        LeafVault.Call[] memory calls = _selfCall(vault, abi.encodeCall(LeafVault.setRoot, (evil)));
        bytes32[67] memory sig = LeafSigner.sign(g, 1, _execDigest(address(vault), 0, 1, calls, 0, DEADLINE));
        bytes32[12] memory gp = paths[1][1][1];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.execute(sig, 1, gp, calls, 0, DEADLINE);
        // ...not by calling the self-only setter...
        vm.expectRevert(LeafVault.NotSelf.selector);
        vault.setRoot(evil);
        // ...and a second proposal only restarts the clock.
        vm.warp(block.timestamp + 6 days);
        _propose(vault, g, 1, evil, 0);
        vm.warp(block.timestamp + 6 days);
        vm.expectRevert(LeafVault.RecoveryNotReady.selector);
        vault.executeRecovery();
        // The owner cancels inside the window.
        _exec(vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.cancelRecovery, ())), 0);
        vm.warp(block.timestamp + 365 days);
        vm.expectRevert(LeafVault.NoPendingRecovery.selector);
        vault.executeRecovery();
        assertEq(vault.root(), firstRoot);
    }

    function test_attack_guardianProposalReplay() public {
        Keys memory g = _guardian();
        bytes32 nr = keccak256("new");
        bytes32[67] memory sig = LeafSigner.sign(g, 0, _recoverDigest(address(vault), 1, 0, nr, 0, DEADLINE));
        bytes32[12] memory gp = paths[1][1][0];
        vault.proposeRecovery(sig, 0, gp, nr, 0, DEADLINE);
        _exec(vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.cancelRecovery, ())), 0);
        // Re-submitting the cancelled proposal fails: its guardian leaf is spent.
        vm.expectRevert(LeafVault.LeafUsed.selector);
        vault.proposeRecovery(sig, 0, gp, nr, 0, DEADLINE);
        // A tampered root under a fresh leaf's signature fails.
        bytes32[67] memory sig1 = LeafSigner.sign(g, 1, _recoverDigest(address(vault), 1, 1, nr, 0, DEADLINE));
        bytes32[12] memory gp1 = paths[1][1][1];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.proposeRecovery(sig1, 1, gp1, keccak256("evil"), 0, DEADLINE);
    }

    function test_attack_guardianProposalOtherChain() public {
        Keys memory g = _guardian();
        bytes32 nr = keccak256("new");
        vm.chainId(1);
        bytes32[67] memory sig = LeafSigner.sign(g, 0, _recoverDigest(address(vault), 1, 0, nr, 0, DEADLINE));
        vm.chainId(99901);
        bytes32[12] memory gp = paths[1][1][0];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.proposeRecovery(sig, 0, gp, nr, 0, DEADLINE);
    }

    // ------------------------------------------------------------------ reentrancy

    function test_attack_reentrancy_fromCallTarget() public {
        Reentrant r = new Reentrant();
        // The target re-enters execute with another validly signed batch (leaf 1) while leaf 0's batch runs.
        LeafVault.Call[] memory inner = _calls1(alice, 5 ether, "");
        (bytes32[67] memory s1, bytes32[12] memory p1) = _sigAndPath(1, inner, 0, DEADLINE);
        r.arm(address(vault), abi.encodeCall(LeafVault.execute, (s1, 1, p1, inner, 0, DEADLINE)));
        _execMain(0, _calls1(address(r), 0, abi.encodeCall(Reentrant.poke, ())));
        assertTrue(r.tried());
        assertFalse(r.succeeded());
        assertEq(bytes4(r.lastError()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        assertEq(alice.balance, 0);
        assertEq(vault.nextLeaf(), 1);
    }

    function test_attack_reentrancy_intoRecoveryAndPropose() public {
        Reentrant r = new Reentrant();
        r.arm(address(vault), abi.encodeCall(LeafVault.executeRecovery, ()));
        _execMain(0, _calls1(address(r), 0, abi.encodeCall(Reentrant.poke, ())));
        assertFalse(r.succeeded());
        assertEq(bytes4(r.lastError()), ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
    }

    function test_attack_reentrancy_fromRelayerPayment() public {
        vm.txGasPrice(1 gwei);
        Reentrant r = new Reentrant();
        LeafVault.Call[] memory inner = _calls1(alice, 5 ether, "");
        (bytes32[67] memory s1, bytes32[12] memory p1) = _sigAndPath(1, inner, 0, DEADLINE);
        r.arm(address(vault), abi.encodeCall(LeafVault.execute, (s1, 1, p1, inner, 0, DEADLINE)));
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        (bytes32[67] memory s0, bytes32[12] memory p0) = _sigAndPath(0, calls, 0.01 ether, DEADLINE);
        r.relay(address(vault), abi.encodeCall(LeafVault.execute, (s0, 0, p0, calls, 0.01 ether, DEADLINE)));
        assertTrue(r.tried());
        assertFalse(r.succeeded());
        assertEq(alice.balance, 0);
        assertEq(bob.balance, 1 ether);
    }

    function test_attack_selfCallToExecute() public {
        // A batch that calls the vault's own execute is blocked by the guard as well.
        LeafVault.Call[] memory inner = _calls1(alice, 5 ether, "");
        (bytes32[67] memory s1, bytes32[12] memory p1) = _sigAndPath(1, inner, 0, DEADLINE);
        LeafVault.Call[] memory outer =
            _selfCall(vault, abi.encodeCall(LeafVault.execute, (s1, 1, p1, inner, 0, DEADLINE)));
        _expectExecRevert(
            vault,
            mainKeys,
            0,
            outer,
            0,
            abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)
        );
    }

    // ------------------------------------------------------------------ relay fee abuse

    function test_attack_relayerGasPriceGouging() public {
        vm.txGasPrice(100_000 gwei);
        _exec(vault, mainKeys, 0, _calls1(bob, 1, ""), 0.002 ether);
        assertEq(relayer.balance, 0.002 ether, "never more than signed");
    }

    function test_attack_nonFactoryCannotClaimExtraGas() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1, "");
        (bytes32[67] memory sig, bytes32[12] memory p) = _sigAndPath(0, calls, 1 ether, DEADLINE);
        vm.expectRevert(LeafVault.NotFactory.selector);
        vault.executeFromFactory(relayer, 10_000_000, sig, 0, p, calls, 1 ether, DEADLINE);
    }
}
