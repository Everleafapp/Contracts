// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LeafChallengeRegistry} from "../../src/funded/LeafChallengeRegistry.sol";
import {FundedBase} from "../utils/FundedBase.sol";

contract ChallengeRegistryTest is FundedBase {
    function test_enterPaysFeeToTreasury() public {
        uint256 t0 = base.balanceOf(treasury);
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        assertEq(id, 1);
        assertEq(base.balanceOf(treasury) - t0, 10e18);
        (bytes32 oid, address w, address a, uint32 tier,, LeafChallengeRegistry.Status st) = reg.challenges(id);
        assertEq(oid, OWNER_ID);
        assertEq(w, ownerW);
        assertEq(a, agent);
        assertEq(tier, TIER);
        assertEq(uint8(st), uint8(LeafChallengeRegistry.Status.Active));
    }

    function test_nativeFee() public {
        vm.prank(admin);
        reg.setFeeToken(address(0));
        vm.deal(ownerW, 20e18);
        uint256 deadline = block.timestamp + 1;
        bytes memory sig = _sign(reg.entryDigest(ownerW, OWNER_ID, TIER, agent, 0, deadline));
        vm.prank(ownerW);
        vm.expectRevert(abi.encodeWithSelector(LeafChallengeRegistry.WrongFee.selector, 1, 10e18));
        reg.enter{value: 1}(TIER, OWNER_ID, agent, deadline, sig);
        vm.prank(ownerW);
        reg.enter{value: 10e18}(TIER, OWNER_ID, agent, deadline, sig);
        assertEq(treasury.balance, 10e18);
    }

    function test_badAttesterRefused() public {
        uint256 deadline = block.timestamp + 1;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(0xBAD, reg.entryDigest(ownerW, OWNER_ID, TIER, agent, 0, deadline));
        vm.prank(ownerW);
        vm.expectRevert(LeafChallengeRegistry.BadSignature.selector);
        reg.enter(TIER, OWNER_ID, agent, deadline, abi.encodePacked(r, s, v));
    }

    function test_signatureBoundToWallet() public {
        uint256 deadline = block.timestamp + 1;
        bytes memory sig = _sign(reg.entryDigest(ownerW, OWNER_ID, TIER, agent, 0, deadline));
        address other = makeAddr("other");
        vm.prank(other);
        vm.expectRevert(LeafChallengeRegistry.BadSignature.selector);
        reg.enter(TIER, OWNER_ID, agent, deadline, sig);
    }

    function test_expiredEntry() public {
        uint256 deadline = block.timestamp - 1;
        bytes memory sig = _sign(reg.entryDigest(ownerW, OWNER_ID, TIER, agent, 0, deadline));
        vm.prank(ownerW);
        vm.expectRevert(LeafChallengeRegistry.Expired.selector);
        reg.enter(TIER, OWNER_ID, agent, deadline, sig);
    }

    function test_inactiveTier() public {
        vm.prank(ownerW);
        vm.expectRevert(abi.encodeWithSelector(LeafChallengeRegistry.TierInactive.selector, 9));
        reg.enter(9, OWNER_ID, agent, block.timestamp, "");
    }

    function test_badTierRefused() public {
        LeafChallengeRegistry.Tier memory t;
        t.active = true;
        vm.prank(admin);
        vm.expectRevert(LeafChallengeRegistry.BadTier.selector);
        reg.setTier(2, t);
    }

    function test_passAndFail() public {
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        _pass(id);
        (,,,,, LeafChallengeRegistry.Status st) = reg.challenges(id);
        assertEq(uint8(st), uint8(LeafChallengeRegistry.Status.Passed));
        assertEq(reg.activeChallengeOf(OWNER_ID), 0);

        uint256 id2 = _enter(ownerW, OWNER_ID, agent);
        LeafChallengeRegistry.Result memory r = _passResult(id2);
        r.passed = false;
        reg.postResult(r, _sign(reg.resultDigest(r)));
        (,,,,, st) = reg.challenges(id2);
        assertEq(uint8(st), uint8(LeafChallengeRegistry.Status.Failed));
    }

    function test_passTooEarly() public {
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        LeafChallengeRegistry.Result memory r = _passResult(id);
        bytes memory sig = _sign(reg.resultDigest(r));
        vm.expectRevert();
        reg.postResult(r, sig);
    }

    function test_passMustMeetRules() public {
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        vm.warp(block.timestamp + 8 days);
        LeafChallengeRegistry.Result memory r = _passResult(id);
        r.trades = 19; // < 20
        bytes memory sig = _sign(reg.resultDigest(r));
        vm.expectRevert(LeafChallengeRegistry.RulesNotMet.selector);
        reg.postResult(r, sig);
        r = _passResult(id);
        r.returnBps = 799;
        sig = _sign(reg.resultDigest(r));
        vm.expectRevert(LeafChallengeRegistry.RulesNotMet.selector);
        reg.postResult(r, sig);
        r = _passResult(id);
        r.maxDrawdownBps = 501;
        sig = _sign(reg.resultDigest(r));
        vm.expectRevert(LeafChallengeRegistry.RulesNotMet.selector);
        reg.postResult(r, sig);
    }

    function test_consumePassOnlyFactoryOnce() public {
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        _pass(id);
        vm.expectRevert(LeafChallengeRegistry.NotFactory.selector);
        reg.consumePass(id);
        vm.prank(address(factory));
        reg.consumePass(id);
        vm.prank(address(factory));
        vm.expectRevert(abi.encodeWithSelector(LeafChallengeRegistry.NotPassed.selector, id));
        reg.consumePass(id);
    }

    function test_attesterRotation() public {
        vm.prank(admin);
        reg.setAttester(makeAddr("newAttester"));
        uint256 deadline = block.timestamp + 1;
        bytes memory sig = _sign(reg.entryDigest(ownerW, OWNER_ID, TIER, agent, 0, deadline));
        vm.prank(ownerW);
        vm.expectRevert(LeafChallengeRegistry.BadSignature.selector);
        reg.enter(TIER, OWNER_ID, agent, deadline, sig);
    }
}
