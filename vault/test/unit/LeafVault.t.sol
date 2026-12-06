// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {IERC1155Receiver} from "@openzeppelin/contracts/token/ERC1155/IERC1155Receiver.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseTest} from "../utils/BaseTest.sol";
import {LeafSigner, Keys} from "../utils/LeafSigner.sol";
import {MockERC20, MockERC721, MockERC1155, Reverter, RejectingRelayer} from "../utils/Mocks.sol";
import {LeafVault} from "../../src/LeafVault.sol";
import {LeafVaultFactory} from "../../src/LeafVaultFactory.sol";

contract LeafVaultTest is BaseTest {
    // ------------------------------------------------------------------ factory

    function test_factory_predictMatchesDeploy() public {
        bytes32 r = keccak256("another root");
        bytes32 s = keccak256("another salt");
        address p = factory.predict(r, s);
        assertEq(p.code.length, 0);
        assertFalse(factory.isVault(p));
        vm.expectEmit(true, true, false, true, address(factory));
        emit LeafVaultFactory.VaultCreated(p, r, s);
        address d = factory.deploy(r, s);
        assertEq(d, p);
        assertTrue(factory.isVault(d));
        assertEq(LeafVault(payable(d)).root(), r);
        assertEq(LeafVault(payable(d)).pubSeed(), s);
        assertEq(LeafVault(payable(d)).nextReserved(), 4080);
        // Idempotent: a second deploy returns the same vault and changes nothing.
        assertEq(factory.deploy(r, s), d);
    }

    function test_factory_addressDependsOnRootAndSalt() public view {
        bytes32 r = keccak256("r");
        bytes32 s = keccak256("s");
        assertTrue(factory.predict(r, s) != factory.predict(r, keccak256("s2")));
        assertTrue(factory.predict(r, s) != factory.predict(keccak256("r2"), s));
        assertFalse(factory.isVault(address(this)));
    }

    function test_factory_zeroRootRejected() public {
        vm.expectRevert(LeafVault.ZeroRoot.selector);
        factory.deploy(bytes32(0), salt);
    }

    function test_initialize_onlyFactoryOnce() public {
        vm.expectRevert(LeafVault.NotFactory.selector);
        vault.initialize(keccak256("x"), salt);
        vm.prank(address(factory));
        vm.expectRevert(LeafVault.AlreadyInitialized.selector);
        vault.initialize(keccak256("x"), salt);
    }

    function test_implementation_isDead() public {
        LeafVault impl = LeafVault(payable(factory.implementation()));
        assertEq(impl.root(), bytes32(uint256(1)));
        vm.prank(address(factory));
        vm.expectRevert(LeafVault.AlreadyInitialized.selector);
        impl.initialize(keccak256("x"), salt);
    }

    // ------------------------------------------------------------------ counterfactual first spend

    function test_counterfactual_depositThenDeployAndExecute() public {
        Keys memory k = Keys({seed: keccak256("fresh"), pubSeed: keccak256("fresh salt"), kind: 0, epoch: 0});
        uint256[] memory real = new uint256[](1);
        real[0] = 0;
        bytes32[] memory nodes = LeafSigner.tree(k, real);
        bytes32 r = LeafSigner.root(nodes);
        address v = factory.predict(r, k.pubSeed);

        // Funds arrive before the vault exists.
        vm.deal(alice, 5 ether);
        vm.prank(alice);
        (bool ok,) = v.call{value: 5 ether}("");
        assertTrue(ok);
        assertEq(v.balance, 5 ether);
        assertEq(v.code.length, 0);

        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        uint256 maxFee = 0.01 ether;
        bytes32[67] memory sig = LeafSigner.sign(k, 0, _execDigest(v, 0, 0, calls, maxFee, DEADLINE));
        bytes32[12] memory p = LeafSigner.path(nodes, 0);
        vm.txGasPrice(3 gwei);
        vm.prank(relayer, relayer);
        address got = factory.deployAndExecute(r, k.pubSeed, sig, 0, p, calls, maxFee, DEADLINE);
        assertEq(got, v);
        assertTrue(factory.isVault(v));
        assertEq(bob.balance, 1 ether);
        uint256 fee = relayer.balance;
        assertGt(fee, 0, "relayer repaid");
        assertLe(fee, maxFee, "fee capped");
        // Repayment covers deployment: well above a plain execute's ~110k gas.
        assertGt(fee, 150_000 * 3 gwei);
        assertEq(v.balance, 4 ether - fee);
        assertEq(LeafVault(payable(v)).nextLeaf(), 1);
    }

    function test_deployAndExecute_onAlreadyDeployedVault() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, calls, 0, DEADLINE);
        bytes32[12] memory p = paths[0][0][0];
        vm.prank(relayer, relayer);
        factory.deployAndExecute(firstRoot, salt, sig, 0, p, calls, 0, DEADLINE);
        assertEq(bob.balance, 1 ether);
    }

    function test_executeFromFactory_onlyFactory() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1 ether, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, calls, 0, DEADLINE);
        bytes32[12] memory p = paths[0][0][0];
        vm.expectRevert(LeafVault.NotFactory.selector);
        vault.executeFromFactory(relayer, 0, sig, 0, p, calls, 0, DEADLINE);
    }

    // ------------------------------------------------------------------ execute

    function test_execute_nativeTransfer() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1.5 ether, "");
        bytes32 digest = _execDigest(address(vault), 0, 0, calls, 0, DEADLINE);
        assertEq(vault.executeDigest(0, calls, 0, DEADLINE), digest);
        vm.expectEmit(true, true, true, true, address(vault));
        emit LeafVault.Executed(0, 0, relayer, digest, 1, 0);
        _execMain(0, calls);
        assertEq(bob.balance, 1.5 ether);
        assertEq(vault.nextLeaf(), 1);
    }

    function test_execute_erc20() public {
        MockERC20 t = new MockERC20();
        t.mint(address(vault), 1000e18);
        _execMain(0, _calls1(address(t), 0, abi.encodeCall(IERC20.transfer, (bob, 250e18))));
        assertEq(t.balanceOf(bob), 250e18);
        assertEq(t.balanceOf(address(vault)), 750e18);
    }

    function test_execute_batch() public {
        MockERC20 t = new MockERC20();
        t.mint(address(vault), 10e18);
        LeafVault.Call[] memory calls = new LeafVault.Call[](3);
        calls[0] = LeafVault.Call(bob, 1 ether, "");
        calls[1] = LeafVault.Call(address(t), 0, abi.encodeCall(IERC20.transfer, (alice, 3e18)));
        calls[2] = LeafVault.Call(address(t), 0, abi.encodeCall(IERC20.approve, (bob, 7e18)));
        _execMain(0, calls);
        assertEq(bob.balance, 1 ether);
        assertEq(t.balanceOf(alice), 3e18);
        assertEq(t.allowance(address(vault), bob), 7e18);
    }

    function test_execute_emptyBatchBurnsLeaf() public {
        _execMain(3, new LeafVault.Call[](0));
        assertEq(vault.nextLeaf(), 4);
    }

    function test_erc721_receiveAndSend() public {
        MockERC721 n = new MockERC721();
        n.mint(address(vault), 7); // _safeMint: needs onERC721Received
        assertEq(n.ownerOf(7), address(vault));
        _execMain(
            0,
            _calls1(
                address(n),
                0,
                abi.encodeWithSignature("safeTransferFrom(address,address,uint256)", address(vault), bob, 7)
            )
        );
        assertEq(n.ownerOf(7), bob);
    }

    function test_erc1155_receiveAndSend() public {
        MockERC1155 m = new MockERC1155();
        m.mint(address(vault), 1, 10);
        uint256[] memory ids = new uint256[](2);
        uint256[] memory amts = new uint256[](2);
        ids[0] = 2;
        ids[1] = 3;
        amts[0] = 5;
        amts[1] = 6;
        m.mintBatch(address(vault), ids, amts);
        assertEq(m.balanceOf(address(vault), 3), 6);
        _execMain(
            0,
            _calls1(
                address(m),
                0,
                abi.encodeWithSignature(
                    "safeTransferFrom(address,address,uint256,uint256,bytes)", address(vault), bob, 1, 4, ""
                )
            )
        );
        assertEq(m.balanceOf(bob, 1), 4);
    }

    function test_supportsInterface() public view {
        assertTrue(vault.supportsInterface(type(IERC165).interfaceId));
        assertTrue(vault.supportsInterface(type(IERC1155Receiver).interfaceId));
        assertTrue(vault.supportsInterface(type(IERC721Receiver).interfaceId));
        assertFalse(vault.supportsInterface(0xffffffff));
    }

    function test_callFailureBubbles() public {
        Reverter r = new Reverter();
        LeafVault.Call[] memory calls = _calls1(address(r), 0, abi.encodeCall(Reverter.boom, ()));
        _expectExecRevert(vault, mainKeys, 0, calls, 0, abi.encodeWithSelector(Reverter.Nope.selector, 42));
        assertEq(vault.nextLeaf(), 0, "a failed batch spends nothing on chain");
    }

    // ------------------------------------------------------------------ leaf ordering

    function test_skipForward_thenNoGoingBack() public {
        _execMain(5, _calls1(bob, 1, ""));
        assertEq(vault.nextLeaf(), 6);
        _expectExecRevert(
            vault, mainKeys, 2, _calls1(bob, 1, ""), 0, abi.encodeWithSelector(LeafVault.LeafUsed.selector)
        );
        _expectExecRevert(
            vault, mainKeys, 5, _calls1(bob, 1, ""), 0, abi.encodeWithSelector(LeafVault.LeafUsed.selector)
        );
        _execMain(6, _calls1(bob, 1, ""));
        _execMain(100, _calls1(bob, 1, ""));
        assertEq(vault.nextLeaf(), 101);
    }

    function test_lastNormalLeaf() public {
        _execMain(4079, _calls1(bob, 1, ""));
        assertEq(vault.nextLeaf(), 4080);
        // Normal leaves are exhausted; reserved leaves still work for regrow.
        _expectExecRevert(
            vault, mainKeys, 4078, _calls1(bob, 1, ""), 0, abi.encodeWithSelector(LeafVault.LeafUsed.selector)
        );
    }

    function test_leafOutOfRange() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1, "");
        bytes32[67] memory sig;
        bytes32[12] memory p;
        vm.expectRevert(LeafVault.LeafOutOfRange.selector);
        vault.execute(sig, 4096, p, calls, 0, DEADLINE);
    }

    function test_deadline() public {
        LeafVault.Call[] memory calls = _calls1(bob, 1, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, calls, 0, block.timestamp);
        bytes32[12] memory p = paths[0][0][0];
        vm.warp(block.timestamp + 1);
        vm.expectRevert(LeafVault.Expired.selector);
        vault.execute(sig, 0, p, calls, 0, block.timestamp - 1);
    }

    // ------------------------------------------------------------------ reserved leaves and regrow

    function test_regrow_withReservedLeaf() public {
        _execMain(2, _calls1(bob, 1, ""));
        Keys memory next = _keys(SEED, 0, 1);
        uint256[] memory real = new uint256[](2);
        real[0] = 0;
        real[1] = 4080;
        bytes32 newRoot = _grow(next, real);
        vm.expectEmit(true, true, false, true, address(vault));
        emit LeafVault.RootRotated(firstRoot, newRoot, 1, false);
        _exec(vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.setRoot, (newRoot))), 0);
        assertEq(vault.root(), newRoot);
        assertEq(vault.epoch(), 1);
        assertEq(vault.nextLeaf(), 0);
        assertEq(vault.nextReserved(), 4080);
        // The old tree is dead: its unused leaf 3 no longer verifies.
        _expectExecRevert(
            vault, mainKeys, 3, _calls1(bob, 1, ""), 0, abi.encodeWithSelector(LeafVault.BadSignature.selector)
        );
        // The new tree signs from leaf 0.
        _exec(vault, next, 0, _calls1(bob, 1 ether, ""), 0);
        assertEq(bob.balance, 1 ether + 1);
    }

    function test_regrow_withNormalLeaf() public {
        Keys memory next = _keys(SEED, 0, 1);
        uint256[] memory real = new uint256[](1);
        real[0] = 0;
        bytes32 newRoot = _regrow(vault, mainKeys, 1, next, real);
        assertEq(vault.root(), newRoot);
        assertEq(vault.epoch(), 1);
    }

    function test_reservedLeaf_doesNotBurnNormalLeaves() public {
        _exec(vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (keccak256("g")))), 0);
        assertEq(vault.nextReserved(), 4081);
        assertEq(vault.nextLeaf(), 0);
        _execMain(0, _calls1(bob, 1, ""));
        _exec(vault, mainKeys, 4082, _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (bytes32(0)))), 0);
        assertEq(vault.nextReserved(), 4083);
        _expectExecRevert(
            vault,
            mainKeys,
            4081,
            _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (bytes32(0)))),
            0,
            abi.encodeWithSelector(LeafVault.LeafUsed.selector)
        );
    }

    function test_reservedLeaf_cannotMoveFunds() public {
        bytes memory err = abi.encodeWithSelector(LeafVault.ReservedLeafCall.selector);
        _expectExecRevert(vault, mainKeys, 4080, _calls1(bob, 1 ether, ""), 0, err);
        MockERC20 t = new MockERC20();
        t.mint(address(vault), 1e18);
        _expectExecRevert(
            vault, mainKeys, 4080, _calls1(address(t), 0, abi.encodeCall(IERC20.transfer, (bob, 1e18))), 0, err
        );
        // Self-call with value, or to anything but the three allowed functions.
        _expectExecRevert(
            vault,
            mainKeys,
            4080,
            _calls1(address(vault), 1, abi.encodeCall(LeafVault.setRoot, (keccak256("x")))),
            0,
            err
        );
        _expectExecRevert(
            vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.executeRecovery, ())), 0, err
        );
        _expectExecRevert(vault, mainKeys, 4080, _selfCall(vault, hex"aabb"), 0, err);
        _expectExecRevert(vault, mainKeys, 4080, _selfCall(vault, ""), 0, err);
        // An allowed call followed by a transfer in the same batch.
        LeafVault.Call[] memory calls = new LeafVault.Call[](2);
        calls[0] = LeafVault.Call(address(vault), 0, abi.encodeCall(LeafVault.setGuardian, (keccak256("g"))));
        calls[1] = LeafVault.Call(bob, 1 ether, "");
        _expectExecRevert(vault, mainKeys, 4080, calls, 0, err);
    }

    function test_reservedLeaf_mayPayRelayFee() public {
        vm.txGasPrice(1 gwei);
        _exec(vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (keccak256("g")))), 1 ether);
        assertGt(relayer.balance, 0);
    }

    function test_selfFunctions_onlySelf() public {
        vm.expectRevert(LeafVault.NotSelf.selector);
        vault.setRoot(keccak256("x"));
        vm.expectRevert(LeafVault.NotSelf.selector);
        vault.setGuardian(keccak256("x"));
        vm.expectRevert(LeafVault.NotSelf.selector);
        vault.cancelRecovery();
    }

    function test_setRoot_zeroRejected() public {
        _expectExecRevert(
            vault,
            mainKeys,
            0,
            _selfCall(vault, abi.encodeCall(LeafVault.setRoot, (bytes32(0)))),
            0,
            abi.encodeWithSelector(LeafVault.ZeroRoot.selector)
        );
    }

    // ------------------------------------------------------------------ relay fee

    function test_relayFee_zeroCapPaysNothing() public {
        vm.txGasPrice(50 gwei);
        _exec(vault, mainKeys, 0, _calls1(bob, 1, ""), 0);
        assertEq(relayer.balance, 0);
    }

    function test_relayFee_capped() public {
        vm.txGasPrice(1000 gwei);
        _exec(vault, mainKeys, 0, _calls1(bob, 1, ""), 0.001 ether);
        assertEq(relayer.balance, 0.001 ether);
    }

    function test_relayFee_tracksGas() public {
        vm.txGasPrice(2 gwei);
        LeafVault.Call[] memory calls = _calls1(bob, 1, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, calls, 1 ether, DEADLINE);
        bytes32[12] memory p = paths[0][0][0];
        vm.prank(relayer, relayer);
        uint256 g0 = gasleft();
        vault.execute(sig, 0, p, calls, 1 ether, DEADLINE);
        uint256 measured = g0 - gasleft();
        uint256 paidGas = relayer.balance / 2 gwei;
        // Paid gas = the call's own gas + base 21,000 + calldata: so above the in-test measurement, and not wildly so.
        assertGt(paidGas, measured);
        assertLt(paidGas, measured + 21_000 + 16 * 3200 + 20_000);
    }

    function test_relayFee_relayerRefusesPayment() public {
        RejectingRelayer rr = new RejectingRelayer();
        vm.txGasPrice(1 gwei);
        LeafVault.Call[] memory calls = _calls1(bob, 1, "");
        bytes32[67] memory sig = _sign(vault, mainKeys, 0, calls, 1 ether, DEADLINE);
        bytes memory data = abi.encodeCall(LeafVault.execute, (sig, 0, paths[0][0][0], calls, 1 ether, DEADLINE));
        vm.expectRevert(LeafVault.RelayFeeUnpaid.selector);
        rr.relay(address(vault), data);
    }

    function test_relayFee_vaultCannotPay() public {
        vm.txGasPrice(1 gwei);
        // The batch spends the whole balance, leaving nothing for the fee.
        _expectExecRevert(
            vault,
            mainKeys,
            0,
            _calls1(bob, 100 ether, ""),
            1 ether,
            abi.encodeWithSelector(LeafVault.RelayFeeUnpaid.selector)
        );
    }

    // ------------------------------------------------------------------ guardian

    function _setGuardian(uint256 leaf) internal returns (Keys memory g) {
        g = _keys(GSEED, 1, vault.guardianEpoch() + 1);
        uint256[] memory real = new uint256[](3);
        real[0] = 0;
        real[1] = 1;
        real[2] = 2;
        bytes32 gr = _grow(g, real);
        vm.expectEmit(true, false, false, true, address(vault));
        emit LeafVault.GuardianSet(gr, uint32(g.epoch));
        _exec(vault, mainKeys, leaf, _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (gr))), 0);
        assertEq(vault.guardianRoot(), gr);
    }

    function _recoveryTree() internal returns (Keys memory nk, bytes32 nr) {
        nk = _keys(keccak256("new device seed"), 0, vault.epoch() + 1);
        uint256[] memory real = new uint256[](1);
        real[0] = 0;
        nr = _grow(nk, real);
    }

    function test_guardian_fullRecovery() public {
        Keys memory g = _setGuardian(0);
        (Keys memory nk, bytes32 nr) = _recoveryTree();
        vm.txGasPrice(1 gwei);
        _propose(vault, g, 0, nr, 0.01 ether);
        assertEq(vault.pendingRoot(), nr);
        assertEq(vault.recoveryReadyAt(), block.timestamp + 7 days);
        assertGt(relayer.balance, 0);

        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(LeafVault.RecoveryNotReady.selector);
        vault.executeRecovery();
        vm.warp(block.timestamp + 1);
        vm.expectEmit(true, false, false, true, address(vault));
        emit LeafVault.GuardianExecuted(nr, 1);
        vm.prank(alice); // anyone
        vault.executeRecovery();
        assertEq(vault.root(), nr);
        assertEq(vault.epoch(), 1);
        assertEq(vault.pendingRoot(), bytes32(0));
        // The recovered tree spends.
        _exec(vault, nk, 0, _calls1(bob, 2 ether, ""), 0);
        assertEq(bob.balance, 2 ether);
    }

    function test_guardian_cancelByMainTree() public {
        Keys memory g = _setGuardian(0);
        (, bytes32 nr) = _recoveryTree();
        _propose(vault, g, 0, nr, 0);
        vm.expectEmit(true, false, false, true, address(vault));
        emit LeafVault.GuardianCancelled(nr);
        _exec(vault, mainKeys, 4080, _selfCall(vault, abi.encodeCall(LeafVault.cancelRecovery, ())), 0);
        assertEq(vault.pendingRoot(), bytes32(0));
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(LeafVault.NoPendingRecovery.selector);
        vault.executeRecovery();
        assertEq(vault.root(), firstRoot);
    }

    function test_guardian_cancelWithoutPending() public {
        _expectExecRevert(
            vault,
            mainKeys,
            0,
            _selfCall(vault, abi.encodeCall(LeafVault.cancelRecovery, ())),
            0,
            abi.encodeWithSelector(LeafVault.NoPendingRecovery.selector)
        );
    }

    function test_guardian_regrowClearsPending() public {
        Keys memory g = _setGuardian(0);
        (, bytes32 nr) = _recoveryTree();
        _propose(vault, g, 0, nr, 0);
        uint256[] memory real = new uint256[](1);
        _regrow(vault, mainKeys, 4080, _keys(SEED, 0, 1), real);
        assertEq(vault.pendingRoot(), bytes32(0));
        vm.warp(block.timestamp + 8 days);
        vm.expectRevert(LeafVault.NoPendingRecovery.selector);
        vault.executeRecovery();
    }

    function test_guardian_newProposalRestartsDelay() public {
        Keys memory g = _setGuardian(0);
        (, bytes32 nr) = _recoveryTree();
        _propose(vault, g, 0, nr, 0);
        vm.warp(block.timestamp + 6 days);
        _propose(vault, g, 1, keccak256("other"), 0);
        assertEq(vault.recoveryReadyAt(), block.timestamp + 7 days);
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(LeafVault.RecoveryNotReady.selector);
        vault.executeRecovery();
    }

    function test_guardian_noGuardian() public {
        Keys memory g = _keys(GSEED, 1, 1);
        uint256[] memory real = new uint256[](1);
        _grow(g, real);
        bytes32[67] memory sig =
            LeafSigner.sign(g, 0, _recoverDigest(address(vault), 1, 0, keccak256("n"), 0, DEADLINE));
        bytes32[12] memory p = paths[1][1][0];
        vm.expectRevert(LeafVault.NoGuardian.selector);
        vault.proposeRecovery(sig, 0, p, keccak256("n"), 0, DEADLINE);
    }

    function test_guardian_leafCannotBeReused() public {
        Keys memory g = _setGuardian(0);
        _propose(vault, g, 1, keccak256("a"), 0);
        assertEq(vault.nextGuardianLeaf(), 2);
        bytes32[67] memory sig =
            LeafSigner.sign(g, 1, _recoverDigest(address(vault), g.epoch, 1, keccak256("b"), 0, DEADLINE));
        bytes32[12] memory p = paths[1][g.epoch][1];
        vm.expectRevert(LeafVault.LeafUsed.selector);
        vault.proposeRecovery(sig, 1, p, keccak256("b"), 0, DEADLINE);
    }

    function test_guardian_replacedTreeIsDead() public {
        Keys memory g1 = _setGuardian(0);
        _setGuardian(1); // guardian epoch 2, a fresh tree
        bytes32[67] memory sig =
            LeafSigner.sign(g1, 0, _recoverDigest(address(vault), 2, 0, keccak256("n"), 0, DEADLINE));
        bytes32[12] memory p = paths[1][1][0];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.proposeRecovery(sig, 0, p, keccak256("n"), 0, DEADLINE);
    }

    function test_guardian_removed() public {
        Keys memory g = _setGuardian(0);
        _exec(vault, mainKeys, 1, _selfCall(vault, abi.encodeCall(LeafVault.setGuardian, (bytes32(0)))), 0);
        bytes32[67] memory sig =
            LeafSigner.sign(g, 0, _recoverDigest(address(vault), g.epoch, 0, keccak256("n"), 0, DEADLINE));
        bytes32[12] memory p = paths[1][g.epoch][0];
        vm.expectRevert(LeafVault.NoGuardian.selector);
        vault.proposeRecovery(sig, 0, p, keccak256("n"), 0, DEADLINE);
    }

    function test_guardian_zeroRootAndExpiry() public {
        Keys memory g = _setGuardian(0);
        bytes32[67] memory sig;
        bytes32[12] memory p = paths[1][g.epoch][0];
        vm.expectRevert(LeafVault.ZeroRoot.selector);
        vault.proposeRecovery(sig, 0, p, bytes32(0), 0, DEADLINE);
        vm.expectRevert(LeafVault.Expired.selector);
        vault.proposeRecovery(sig, 0, p, keccak256("n"), 0, block.timestamp - 1);
        vm.expectRevert(LeafVault.LeafOutOfRange.selector);
        vault.proposeRecovery(sig, 4096, p, keccak256("n"), 0, DEADLINE);
    }

    function test_guardian_cannotUseMainTree() public {
        _setGuardian(0);
        // A main-tree signature over the recover digest does not verify against the guardian root.
        bytes32[67] memory sig =
            LeafSigner.sign(mainKeys, 1, _recoverDigest(address(vault), 1, 1, keccak256("n"), 0, DEADLINE));
        bytes32[12] memory p = paths[0][0][1];
        vm.expectRevert(LeafVault.BadSignature.selector);
        vault.proposeRecovery(sig, 1, p, keccak256("n"), 0, DEADLINE);
    }

    function test_executeRecovery_nothingPending() public {
        vm.expectRevert(LeafVault.NoPendingRecovery.selector);
        vault.executeRecovery();
    }
}
