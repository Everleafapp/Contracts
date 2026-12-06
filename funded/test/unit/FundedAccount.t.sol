// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LeafFundedAccount} from "../../src/funded/LeafFundedAccount.sol";
import {LeafFundedAccountFactory} from "../../src/funded/LeafFundedAccountFactory.sol";
import {FundedBase} from "../utils/FundedBase.sol";

contract FundedAccountTest is FundedBase {
    function test_liveSwitchDefaultsOff() public {
        assertFalse(factory.fundedLive());
        _stake(1_000_000e18);
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        _pass(id);
        vm.prank(admin);
        vm.expectRevert(LeafFundedAccountFactory.NotLive.selector);
        factory.openAccount(id, SIZE);
    }

    function test_openAccount() public {
        LeafFundedAccount a = _openAccount();
        assertEq(base.balanceOf(address(a)), SIZE);
        assertEq(a.principal(), SIZE);
        assertEq(a.owner(), ownerW);
        assertEq(a.agent(), agent);
        assertEq(factory.totalAllocated(), SIZE);
        assertEq(factory.accountOf(OWNER_ID), address(a));
        assertTrue(factory.isAccount(address(a)));
        // 5000 / leverage 5 = 1000 base of stake = 100k LEAF at 0.01
        assertEq(a.stakeLocked(), 100_000e18);
        (, uint256 locked,,) = pool.stakes(ownerW);
        assertEq(locked, 100_000e18);
        vm.expectRevert();
        a.initialize(bytes32(0), agent, agent, 1, 1, 1, 0); // cannot re-initialize
    }

    function test_sizeLimitedByStake() public {
        _stake(50_000e18); // 500 base x5 = 2500
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        _pass(id);
        vm.startPrank(admin);
        factory.setFundedLive(true);
        LeafFundedAccount a = LeafFundedAccount(factory.openAccount(id, SIZE));
        vm.stopPrank();
        assertEq(a.principal(), 2_500e18);
        assertEq(a.stakeLocked(), 50_000e18);
    }

    function test_totalCap() public {
        vm.prank(admin);
        factory.setCaps(5_000e18, 4_000e18);
        _stake(1_000_000e18);
        uint256 id = _enter(ownerW, OWNER_ID, agent);
        _pass(id);
        vm.startPrank(admin);
        factory.setFundedLive(true);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccountFactory.OverCap.selector, 5_000e18, 4_000e18));
        factory.openAccount(id, SIZE);
        vm.stopPrank();
    }

    function test_capLoweredBelowAllocated() public {
        _openAccount();
        vm.prank(admin);
        factory.setCaps(5_000e18, 1_000e18); // now below the 5,000 already out
        bytes32 oid2 = keccak256("person-2");
        address w2 = makeAddr("w2");
        base.mint(w2, 100e18);
        stakeTok.mint(w2, 1_000_000e18);
        vm.startPrank(w2);
        stakeTok.approve(address(pool), 1_000_000e18);
        pool.stake(1_000_000e18);
        vm.stopPrank();
        uint256 id = _enter(w2, oid2, agent);
        _pass(id);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccountFactory.OverCap.selector, 5_000e18, 0));
        factory.openAccount(id, SIZE);
    }

    function test_perAccountCap() public {
        vm.prank(admin);
        factory.setCaps(1_000e18, 50_000e18);
        LeafFundedAccount a = _openAccount();
        assertEq(a.principal(), 1_000e18);
    }

    function test_onePerOwnerId() public {
        _openAccount();
        uint256 id2 = _enter(ownerW, OWNER_ID, agent);
        _pass(id2);
        vm.prank(admin);
        vm.expectRevert();
        factory.openAccount(id2, SIZE);
    }

    function test_tradeAndEquity() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_000e18);
        assertApproxEqAbs(got, 1_000e18, 1);
        assertEq(a.heldTokens().length, 1);
        assertApproxEqAbs(a.equity(), SIZE, 2);
        _sell(a, address(tokA), got);
        assertEq(a.heldTokens().length, 0);
    }

    function test_onlyAgentTrades() public {
        LeafFundedAccount a = _openAccount();
        vm.prank(ownerW);
        vm.expectRevert(LeafFundedAccount.NotAgent.selector);
        a.trade(address(venue), address(base), address(tokA), 1e18, 1, "");
    }

    function test_positionTooLarge() public {
        LeafFundedAccount a = _openAccount();
        vm.prank(agent);
        vm.expectRevert();
        a.trade(address(venue), address(base), address(tokA), 1_300e18, 1, ""); // > 25 %
    }

    function test_maxOpenPositions() public {
        vm.prank(admin);
        factory.setRisk(LeafFundedAccountFactory.Risk({maxPositionBps: 2_500, maxOpenPositions: 2, maxSlippageBps: 100, leverage: 5}));
        LeafFundedAccount a = _openAccount();
        _buy(a, address(tokA), 500e18);
        _buy(a, address(tokB), 500e18);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.TooManyPositions.selector, 3));
        a.trade(address(venue), address(base), address(tokC), 500e18, 1, "");
    }

    function test_drawdownFreezes() public {
        LeafFundedAccount a = _openAccount();
        _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 0.7e18); // -300 = -6 %
        assertTrue(a.checkRisk());
        assertEq(uint8(a.state()), uint8(LeafFundedAccount.State.Frozen));
        vm.prank(agent);
        vm.expectRevert(LeafFundedAccount.NotActive.selector);
        a.trade(address(venue), address(tokA), address(base), 1e18, 1, "");
    }

    function test_dailyLossFreezes() public {
        LeafFundedAccount a = _openAccount();
        _buy(a, address(tokA), 1_200e18);
        ps.set(address(tokA), 0.85e18); // -180 = -3.6 % in a day, drawdown floor (-5 %) not hit
        vm.expectEmit(address(a));
        emit LeafFundedAccount.Frozen(2, a.equity());
        a.checkRisk();
    }

    function test_breachDuringTradeFreezesNotReverts() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_200e18);
        ps.set(address(tokA), 0.85e18);
        _sell(a, address(tokA), got / 2); // the trade happens, then the account freezes
        assertEq(uint8(a.state()), uint8(LeafFundedAccount.State.Frozen));
    }

    function test_newDayResetsDailyBase() public {
        LeafFundedAccount a = _openAccount();
        _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 0.98e18); // -20, fine
        vm.warp(block.timestamp + 1 days);
        a.checkRisk();
        assertApproxEqAbs(a.dayStartEquity(), SIZE - 20e18, 2);
    }

    function test_unwindSettleWithLossSlashes() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 0.1e18); // equity 4100, floor 4750: excess 650 base
        a.checkRisk();
        vm.prank(keeper);
        a.unwind(address(venue), address(tokA), got, 1, "");
        uint256 bal = base.balanceOf(address(a));
        uint256 tBase = base.balanceOf(treasury);
        a.settle();
        assertEq(base.balanceOf(treasury) - tBase, bal, "everything back to the treasury");
        assertApproxEqAbs(stakeTok.balanceOf(treasury), 65_000e18, 1e3, "650 base of stake slashed");
        (uint256 active, uint256 locked,,) = pool.stakes(ownerW);
        assertEq(locked, 0, "rest unlocked");
        assertEq(active + stakeTok.balanceOf(treasury), 1_000_000e18);
        assertEq(factory.totalAllocated(), 0);
        assertEq(factory.accountOf(OWNER_ID), address(0));
        assertEq(uint8(a.state()), uint8(LeafFundedAccount.State.Closed));
    }

    function test_slashCappedAtLockedStake() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 0.1e18);
        a.checkRisk();
        vm.prank(keeper);
        a.unwind(address(venue), address(tokA), got, 1, "");
        ps.set(address(stakeTok), 0.001e18); // LEAF fell 10x: 650 base would be 650k LEAF
        a.settle();
        assertEq(stakeTok.balanceOf(treasury), 100_000e18, "never more than locked");
    }

    function test_lossWithinDrawdownNotSlashed() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 0.7e18);
        a.checkRisk();
        vm.prank(keeper);
        a.unwind(address(venue), address(tokA), got, 1, ""); // 4700 back: 50 past the floor
        a.settle();
        assertApproxEqAbs(stakeTok.balanceOf(treasury), 5_000e18, 1e3);
    }

    function test_payoutSplits() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 1.5e18);
        _sell(a, address(tokA), got);
        uint256 profit = base.balanceOf(address(a)) - SIZE;
        vm.expectRevert();
        a.payout(); // too soon
        vm.warp(block.timestamp + 7 days);
        uint256 o0 = base.balanceOf(ownerW);
        uint256 t0 = base.balanceOf(treasury);
        a.payout();
        uint256 toOwner = base.balanceOf(ownerW) - o0;
        uint256 toTreasury = base.balanceOf(treasury) - t0;
        assertEq(toOwner, profit * 8_000 / 10_000);
        assertEq(toOwner + toTreasury, profit);
        assertEq(base.balanceOf(address(a)), SIZE, "principal stays");
        assertEq(base.balanceOf(agent), 0);
    }

    function test_payoutRules() public {
        LeafFundedAccount a = _openAccount();
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(LeafFundedAccount.NoProfit.selector);
        a.payout();
        _buy(a, address(tokA), 100e18);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.StillHolding.selector, 1));
        a.payout();
    }

    function test_adminCloseWithProfit() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 1.2e18);
        vm.prank(admin);
        factory.freezeAccount(address(a));
        vm.prank(keeper);
        a.unwind(address(venue), address(tokA), got, 1, "");
        uint256 profit = base.balanceOf(address(a)) - SIZE;
        uint256 o0 = base.balanceOf(ownerW);
        uint256 t0 = base.balanceOf(treasury);
        a.settle();
        assertEq(base.balanceOf(ownerW) - o0, profit * 8_000 / 10_000);
        assertEq(base.balanceOf(treasury) - t0, SIZE + profit - profit * 8_000 / 10_000);
        (, uint256 locked,,) = pool.stakes(ownerW);
        assertEq(locked, 0);
        assertEq(stakeTok.balanceOf(treasury), 0, "no slash on profit");
    }

    function test_unwindRules() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 500e18);
        vm.prank(keeper);
        vm.expectRevert(LeafFundedAccount.NotFrozen.selector);
        a.unwind(address(venue), address(tokA), got, 1, "");
        vm.prank(admin);
        factory.freezeAccount(address(a));
        vm.prank(agent);
        vm.expectRevert(LeafFundedAccount.NotKeeper.selector);
        a.unwind(address(venue), address(tokA), got, 1, "");
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.StillHolding.selector, 1));
        a.settle();
        // a delisted token can still be unwound
        vm.prank(attester);
        factory.setToken(address(tokA), false, 0, 0);
        vm.prank(keeper);
        a.unwind(address(venue), address(tokA), got, 1, "");
        a.settle();
    }

    function test_liveOffStopsTradingNotUnwinding() public {
        LeafFundedAccount a = _openAccount();
        uint256 got = _buy(a, address(tokA), 500e18);
        vm.startPrank(admin);
        factory.setFundedLive(false);
        factory.freezeAccount(address(a));
        vm.stopPrank();
        vm.prank(keeper);
        a.unwind(address(venue), address(tokA), got, 1, "");
        a.settle();
        assertEq(base.balanceOf(address(a)), 0);
    }

    function test_onlyAdminOrKeeperFreezes() public {
        LeafFundedAccount a = _openAccount();
        vm.prank(agent);
        vm.expectRevert(LeafFundedAccountFactory.NotKeeper.selector);
        factory.freezeAccount(address(a));
        vm.expectRevert(LeafFundedAccount.NotFactory.selector);
        a.freeze();
    }

    function test_setRiskBounds() public {
        vm.startPrank(admin);
        vm.expectRevert(LeafFundedAccountFactory.BadParam.selector);
        factory.setRisk(LeafFundedAccountFactory.Risk({maxPositionBps: 2_500, maxOpenPositions: 5, maxSlippageBps: 1_001, leverage: 5}));
        vm.expectRevert(LeafFundedAccountFactory.BadParam.selector);
        factory.setSplit(10_001, 7 days);
        vm.stopPrank();
    }

    function testFuzz_profitSplitSums(uint256 profitRaw, uint16 shareBps) public {
        shareBps = uint16(bound(shareBps, 0, 10_000));
        vm.prank(admin);
        factory.setSplit(shareBps, 7 days);
        LeafFundedAccount a = _openAccount();
        uint256 profit = bound(profitRaw, 1, 1e24);
        base.mint(address(a), profit); // realized profit landing in the account
        vm.warp(block.timestamp + 7 days);
        uint256 o0 = base.balanceOf(ownerW);
        uint256 t0 = base.balanceOf(treasury);
        a.payout();
        uint256 o = base.balanceOf(ownerW) - o0;
        uint256 t = base.balanceOf(treasury) - t0;
        assertEq(o + t, profit, "split sums to the profit");
        assertEq(o, profit * shareBps / 10_000);
        assertEq(base.balanceOf(address(a)), SIZE);
    }
}
