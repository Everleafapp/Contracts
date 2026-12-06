// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LeafSigner, Keys} from "../utils/LeafSigner.sol";
import {LeafVault} from "../../src/LeafVault.sol";
import {LeafVaultFactory} from "../../src/LeafVaultFactory.sol";

/// @notice Drives one vault through valid spends (with skip-forward), regrows, donations, and a steady stream of
///         attacks (reused leaves, forged and tampered signatures, fee overreach). Ghost variables record what should
///         have happened; the invariant contract compares them with the chain.
contract Handler is Test {
    LeafVaultFactory public factory;
    LeafVault public vault;
    bytes32 internal constant SEED = keccak256("everleaf invariant seed");
    bytes32 public pubSeed;

    uint256 internal constant WINDOW = 24; // real normal leaves per tree: 0..23
    uint256 internal constant RESERVED_REAL = 4; // real reserved leaves: 4080..4083
    uint256 internal constant DEADLINE = type(uint64).max;
    uint256 internal constant MAX_REGROWS = 2;

    address[3] internal recipients;
    address internal relayer = makeAddr("inv relayer");

    mapping(uint256 => mapping(uint256 => bytes32[12])) internal paths; // epoch => leaf => path

    // ghosts
    uint256 public ghostIn; // donations
    uint256 public ghostOut; // signed transfers that executed
    uint256 public ghostFees; // relay fees paid
    uint256 public ghostFeeOverCap;
    uint256 public ghostReuseAccepted;
    uint256 public ghostForgeryAccepted;
    uint256 public ghostTamperAccepted;
    uint256 public ghostValidRejected;
    uint256 public ghostRegrows;
    uint256 public ghostValidExecs;
    uint256 public ghostAttacks;

    constructor() {
        factory = new LeafVaultFactory();
        pubSeed = LeafSigner.pubSeedOf(SEED);
        bytes32 r = _grow(0);
        vault = LeafVault(payable(factory.deploy(r, pubSeed)));
        vm.deal(address(vault), 1000 ether);
        recipients = [makeAddr("r0"), makeAddr("r1"), makeAddr("r2")];
    }

    function _keys(uint256 epoch) internal view returns (Keys memory) {
        return Keys({seed: SEED, pubSeed: pubSeed, kind: 0, epoch: epoch});
    }

    function _grow(uint256 epoch) internal returns (bytes32) {
        uint256[] memory real = new uint256[](WINDOW + RESERVED_REAL);
        for (uint256 i; i < WINDOW; ++i) {
            real[i] = i;
        }
        for (uint256 i; i < RESERVED_REAL; ++i) {
            real[WINDOW + i] = 4080 + i;
        }
        bytes32[] memory nodes = LeafSigner.tree(_keys(epoch), real);
        for (uint256 j; j < real.length; ++j) {
            paths[epoch][real[j]] = LeafSigner.path(nodes, real[j]);
        }
        return LeafSigner.root(nodes);
    }

    function _digest(uint256 epoch, uint256 leaf, LeafVault.Call[] memory calls, uint256 fee)
        internal
        view
        returns (bytes32)
    {
        bytes memory packed;
        for (uint256 i; i < calls.length; ++i) {
            packed = abi.encodePacked(
                packed,
                keccak256(
                    abi.encode(
                        keccak256("everleaf/leafvault/v1/call"),
                        calls[i].target,
                        calls[i].value,
                        keccak256(calls[i].data)
                    )
                )
            );
        }
        return keccak256(
            abi.encode(
                keccak256("everleaf/leafvault/v1/execute"),
                block.chainid,
                address(vault),
                epoch,
                leaf,
                keccak256(packed),
                fee,
                DEADLINE
            )
        );
    }

    function _transfer(uint256 who, uint256 amount) internal view returns (LeafVault.Call[] memory c) {
        c = new LeafVault.Call[](1);
        c[0] = LeafVault.Call(recipients[who % 3], amount, "");
    }

    function _submit(uint256 leaf, bytes32[67] memory sig, LeafVault.Call[] memory c, uint256 fee)
        internal
        returns (bool ok, uint256 paid)
    {
        uint256 before = relayer.balance;
        bytes32[12] memory p = paths[vault.epoch()][leaf];
        vm.prank(relayer, relayer); // after every other external call: prank applies to the very next one
        try vault.execute(sig, leaf, p, c, fee, DEADLINE) {
            ok = true;
            paid = relayer.balance - before;
        } catch {}
    }

    // ------------------------------------------------------------------ honest actions

    function spend(uint256 skip, uint256 who, uint256 amount, uint256 cap, uint64 gasPrice) external {
        uint256 ep = vault.epoch();
        uint256 leaf = vault.nextLeaf() + bound(skip, 0, 3);
        if (leaf >= WINDOW) return; // out of real keys for this tree: regrow will happen
        uint256 bal = address(vault).balance;
        cap = bound(cap, 0, bal / 2 < 0.05 ether ? bal / 2 : 0.05 ether);
        amount = bound(amount, 0, (bal - cap) / 2);
        vm.txGasPrice(bound(gasPrice, 0, 200 gwei));
        LeafVault.Call[] memory c = _transfer(who, amount);
        bytes32[67] memory sig = LeafSigner.sign(_keys(ep), leaf, _digest(ep, leaf, c, cap));
        (bool ok, uint256 paid) = _submit(leaf, sig, c, cap);
        if (!ok) {
            ghostValidRejected++;
            return;
        }
        ghostValidExecs++;
        ghostOut += amount;
        ghostFees += paid;
        if (paid > cap) ghostFeeOverCap++;
    }

    function regrow(uint256 skip) external {
        if (ghostRegrows >= MAX_REGROWS) return;
        uint256 ep = vault.epoch();
        uint256 leaf = vault.nextReserved() + bound(skip, 0, 1);
        if (leaf >= 4080 + RESERVED_REAL) return;
        bytes32 newRoot = _grow(ep + 1);
        LeafVault.Call[] memory c = new LeafVault.Call[](1);
        c[0] = LeafVault.Call(address(vault), 0, abi.encodeCall(LeafVault.setRoot, (newRoot)));
        bytes32[67] memory sig = LeafSigner.sign(_keys(ep), leaf, _digest(ep, leaf, c, 0));
        (bool ok,) = _submit(leaf, sig, c, 0);
        if (!ok) {
            ghostValidRejected++;
            return;
        }
        ghostRegrows++;
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(vault).call{value: amount}("");
        require(ok);
        ghostIn += amount;
    }

    function wait(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 0, 30 days));
    }

    // ------------------------------------------------------------------ attacks

    /// A correctly signed new message on an already used leaf.
    function reuse(uint256 pick, uint256 who, uint256 amount) external {
        uint256 ep = vault.epoch();
        uint256 next = vault.nextLeaf();
        if (next == 0) return;
        uint256 leaf = bound(pick, 0, next - 1);
        if (leaf >= WINDOW) return;
        LeafVault.Call[] memory c = _transfer(who, bound(amount, 1, 1 ether));
        bytes32[67] memory sig = LeafSigner.sign(_keys(ep), leaf, _digest(ep, leaf, c, 0));
        ghostAttacks++;
        (bool ok,) = _submit(leaf, sig, c, 0);
        if (ok) ghostReuseAccepted++;
    }

    /// Random signature words on an unused leaf.
    function forge(uint256 skip, bytes32 r, uint256 who) external {
        uint256 leaf = vault.nextLeaf() + bound(skip, 0, 3);
        if (leaf >= WINDOW) return;
        bytes32[67] memory sig;
        for (uint256 i; i < 67; ++i) {
            sig[i] = keccak256(abi.encode(r, i));
        }
        ghostAttacks++;
        (bool ok,) = _submit(leaf, sig, _transfer(who, 1 ether), 0);
        if (ok) ghostForgeryAccepted++;
    }

    /// A valid signature with the amount, recipient or fee changed.
    function tamper(uint256 skip, uint256 who, uint256 amount, uint8 mode) external {
        uint256 ep = vault.epoch();
        uint256 leaf = vault.nextLeaf() + bound(skip, 0, 3);
        if (leaf >= WINDOW) return;
        amount = bound(amount, 0, 1 ether);
        LeafVault.Call[] memory c = _transfer(who, amount);
        bytes32[67] memory sig = LeafSigner.sign(_keys(ep), leaf, _digest(ep, leaf, c, 0));
        uint256 fee;
        mode = mode % 3;
        if (mode == 0) c[0].value = amount + 1;
        else if (mode == 1) c[0].target = recipients[(who % 3 + 1) % 3];
        else fee = 1 ether;
        vm.txGasPrice(1 gwei);
        ghostAttacks++;
        (bool ok,) = _submit(leaf, sig, c, fee);
        if (ok) ghostTamperAccepted++;
    }

    /// A transfer signed by a reserved leaf.
    function reservedDrain(uint256 who) external {
        uint256 ep = vault.epoch();
        uint256 leaf = vault.nextReserved();
        if (leaf >= 4080 + RESERVED_REAL) return;
        LeafVault.Call[] memory c = _transfer(who, 1 ether);
        bytes32[67] memory sig = LeafSigner.sign(_keys(ep), leaf, _digest(ep, leaf, c, 0));
        ghostAttacks++;
        (bool ok,) = _submit(leaf, sig, c, 0);
        if (ok) ghostForgeryAccepted++;
    }

    receive() external payable {}
}
