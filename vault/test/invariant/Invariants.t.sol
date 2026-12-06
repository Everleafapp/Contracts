// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Handler} from "./Handler.sol";
import {LeafVault} from "../../src/LeafVault.sol";

contract InvariantsTest is Test {
    Handler internal h;
    LeafVault internal vault;
    uint256 internal constant START = 1000 ether;

    uint256 internal lastEpoch;
    uint256 internal lastNext;
    uint256 internal lastReserved;

    function setUp() public {
        vm.warp(1_800_000_000);
        h = new Handler();
        vault = h.vault();
        lastReserved = 4080;
        targetContract(address(h));
        // Plain EOAs only: a fuzzed sender equal to the vault would have its balance touched by the tx accounting.
        targetSender(makeAddr("caller one"));
        targetSender(makeAddr("caller two"));
        bytes4[] memory sel = new bytes4[](8);
        sel[0] = Handler.spend.selector;
        sel[1] = Handler.regrow.selector;
        sel[2] = Handler.donate.selector;
        sel[3] = Handler.wait.selector;
        sel[4] = Handler.reuse.selector;
        sel[5] = Handler.forge.selector;
        sel[6] = Handler.tamper.selector;
        sel[7] = Handler.reservedDrain.selector;
        targetSelector(FuzzSelector({addr: address(h), selectors: sel}));
    }

    /// (epoch, nextLeaf) and (epoch, nextReserved) only ever move forward.
    function invariant_leafCountersMonotonic() public {
        uint256 ep = vault.epoch();
        uint256 next = vault.nextLeaf();
        uint256 res = vault.nextReserved();
        assertGe(ep, lastEpoch, "epoch went back");
        if (ep == lastEpoch) {
            assertGe(next, lastNext, "nextLeaf went back");
            assertGe(res, lastReserved, "nextReserved went back");
        }
        assertLe(next, 4080);
        assertGe(res, 4080);
        assertLe(res, 4096);
        lastEpoch = ep;
        lastNext = next;
        lastReserved = res;
    }

    function invariant_noLeafReuseAccepted() public view {
        assertEq(h.ghostReuseAccepted(), 0);
    }

    /// Funds leave only through signed batches (and the signed, capped relay fee).
    function invariant_fundsOnlyMoveWithValidSignature() public view {
        assertEq(h.ghostForgeryAccepted(), 0, "forgery");
        assertEq(h.ghostTamperAccepted(), 0, "tamper");
        assertEq(address(vault).balance, START + h.ghostIn() - h.ghostOut() - h.ghostFees(), "balance");
    }

    function invariant_relayFeeNeverAboveCap() public view {
        assertEq(h.ghostFeeOverCap(), 0);
    }

    function invariant_honestBatchesAlwaysAccepted() public view {
        assertEq(h.ghostValidRejected(), 0);
    }

    function invariant_callSummary() public view {
        // Visible with -vv: how much the run actually exercised.
        h.ghostValidExecs();
        h.ghostAttacks();
        h.ghostRegrows();
    }

    function afterInvariant() public view {
        // Sanity: the vault never ends up paying out more than it held.
        assertLe(h.ghostOut() + h.ghostFees(), START + h.ghostIn());
        console2.log("valid execs", h.ghostValidExecs(), "attacks refused", h.ghostAttacks());
        console2.log("regrows", h.ghostRegrows(), "epoch", vault.epoch());
    }
}
