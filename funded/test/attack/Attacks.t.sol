// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LeafFundedAccount} from "../../src/funded/LeafFundedAccount.sol";
import {LeafFundedAccountFactory} from "../../src/funded/LeafFundedAccountFactory.sol";
import {LeafChallengeRegistry} from "../../src/funded/LeafChallengeRegistry.sol";
import {FundedBase} from "../utils/FundedBase.sol";
import {MockAdapter, MockToken} from "../utils/Mocks.sol";

/// @notice What a dishonest agent, owner, venue or relayer could try.
contract AttacksTest is FundedBase {
    LeafFundedAccount a;
    address thief = makeAddr("thief");

    function setUp() public override {
        super.setUp();
        a = _openAccount();
    }

    // ---------------------------------------------------------------- venues and tokens

    function test_routerNotAllowlisted() public {
        MockAdapter rogue = new MockAdapter(ps, address(base));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.AdapterNotAllowed.selector, address(rogue)));
        a.trade(address(rogue), address(base), address(tokA), 100e18, 1, "");
    }

    function test_adapterDelistedMidway() public {
        vm.prank(admin);
        factory.setAdapter(address(venue), false);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.AdapterNotAllowed.selector, address(venue)));
        a.trade(address(venue), address(base), address(tokA), 100e18, 1, "");
    }

    function test_tokenNotAllowlisted() public {
        MockToken e = new MockToken("E");
        ps.set(address(e), 1e18);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.TokenNotAllowed.selector, address(e)));
        a.trade(address(venue), address(base), address(e), 100e18, 1, "");
    }

    function test_tokenTooYoungOrShallow() public {
        vm.prank(attester);
        factory.setToken(address(tokA), true, uint64(block.timestamp - 1 days), 1_000_000e18);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.TokenNotAllowed.selector, address(tokA)));
        a.trade(address(venue), address(base), address(tokA), 100e18, 1, "");
        vm.prank(attester);
        factory.setToken(address(tokA), true, uint64(block.timestamp - 30 days), 1_000e18);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.TokenNotAllowed.selector, address(tokA)));
        a.trade(address(venue), address(base), address(tokA), 100e18, 1, "");
    }

    /// @notice Self-dealing: the owner launched tokB from a linked wallet; the attester blocks it for this account.
    function test_selfDealingBlocked() public {
        address[] memory list = new address[](1);
        list[0] = address(tokB);
        vm.prank(agent);
        vm.expectRevert(LeafFundedAccountFactory.NotAttester.selector);
        factory.setBlocked(address(a), list, true);
        vm.prank(attester);
        factory.setBlocked(address(a), list, true);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.TokenNotAllowed.selector, address(tokB)));
        a.trade(address(venue), address(base), address(tokB), 100e18, 1, "");
        assertTrue(factory.tradable(makeAddr("otherAccount"), address(tokB)), "only this account");
    }

    function test_cannotListBaseAsToken() public {
        vm.prank(attester);
        vm.expectRevert(LeafFundedAccountFactory.BadParam.selector);
        factory.setToken(address(base), false, 0, 0);
    }

    // ---------------------------------------------------------------- sandwich / bad fills

    function test_sandwichBeyondSlippageReverts() public {
        venue.setHaircut(200); // the fill is 2 % worse than the TWAP: a sandwich or a thin route
        vm.prank(agent);
        vm.expectRevert();
        a.trade(address(venue), address(base), address(tokA), 1_000e18, 1, "");
        venue.setHaircut(50); // 0.5 % passes the 1 % cap
        _buy(a, address(tokA), 1_000e18);
    }

    function test_adapterSendsOutputElsewhere() public {
        venue.setMode(1, thief);
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(LeafFundedAccount.BadSwap.selector, 1_000e18, 0));
        a.trade(address(venue), address(base), address(tokA), 1_000e18, 1, "");
    }

    /// @notice A venue skimming part of the output is bounded by the slippage cap (an honest limit, see README).
    function test_skimmingBoundedBySlippageCap() public {
        venue.setMode(4, thief); // skims 1 %
        vm.prank(admin);
        factory.setRisk(LeafFundedAccountFactory.Risk({maxPositionBps: 2_500, maxOpenPositions: 5, maxSlippageBps: 50, leverage: 5}));
        vm.prank(agent);
        vm.expectRevert();
        a.trade(address(venue), address(base), address(tokA), 1_000e18, 1, "");
    }

    function test_adapterPullsMoreThanApproved() public {
        venue.setMode(3, thief);
        vm.prank(agent);
        vm.expectRevert();
        a.trade(address(venue), address(base), address(tokA), 1_000e18, 1, "");
        assertEq(base.allowance(address(a), address(venue)), 0);
    }

    function test_noLeftoverApproval() public {
        _buy(a, address(tokA), 100e18);
        assertEq(base.allowance(address(a), address(venue)), 0);
    }

    // ---------------------------------------------------------------- reentrancy

    function test_reentrantTradeBlocked() public {
        venue.setMode(2, thief);
        venue.setReenter(address(a), abi.encodeCall(LeafFundedAccount.trade, (address(venue), address(base), address(tokA), 1e18, 1, "")));
        vm.prank(agent);
        vm.expectRevert(bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        a.trade(address(venue), address(base), address(tokA), 100e18, 1, "");
    }

    function test_reentrantSettleAndPayoutBlocked() public {
        venue.setMode(2, thief);
        venue.setReenter(address(a), abi.encodeCall(LeafFundedAccount.payout, ()));
        vm.prank(agent);
        vm.expectRevert(bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        a.trade(address(venue), address(base), address(tokA), 100e18, 1, "");
        venue.setReenter(address(a), abi.encodeCall(LeafFundedAccount.checkRisk, ()));
        vm.prank(agent);
        vm.expectRevert(bytes4(keccak256("ReentrancyGuardReentrantCall()")));
        a.trade(address(venue), address(base), address(tokA), 100e18, 1, "");
    }

    // ---------------------------------------------------------------- principal

    function test_agentHasNoWithdrawPath() public {
        bytes4[6] memory sels = [
            bytes4(keccak256("withdraw(uint256)")),
            bytes4(keccak256("withdraw(address,uint256)")),
            bytes4(keccak256("transfer(address,uint256)")),
            bytes4(keccak256("sweep(address)")),
            bytes4(keccak256("execute(address,bytes)")),
            bytes4(keccak256("multicall(bytes[])"))
        ];
        for (uint256 i; i < sels.length; i++) {
            vm.prank(agent);
            (bool ok,) = address(a).call(abi.encodeWithSelector(sels[i], agent, 1));
            assertFalse(ok);
        }
        // trading base for base, or to the agent as a "token", is refused
        vm.prank(agent);
        vm.expectRevert(LeafFundedAccount.SameToken.selector);
        a.trade(address(venue), address(base), address(base), 1e18, 1, "");
        assertEq(base.balanceOf(agent), 0);
    }

    // ---------------------------------------------------------------- attester / sybil

    function test_attesterResultReplay() public {
        base.mint(makeAddr("w2"), 100e18);
        uint256 id = _enter(makeAddr("w2"), keccak256("person-2"), agent);
        vm.warp(block.timestamp + 8 days);
        LeafChallengeRegistry.Result memory r = _passResult(id);
        bytes memory sig = _sign(reg.resultDigest(r));
        reg.postResult(r, sig);
        vm.expectRevert(abi.encodeWithSelector(LeafChallengeRegistry.NotActive.selector, id));
        reg.postResult(r, sig);
    }

    function test_resultReplayOnAnotherRegistry() public {
        LeafChallengeRegistry reg2 = new LeafChallengeRegistry(admin, attester, treasury, address(base));
        vm.startPrank(admin);
        reg2.setTier(TIER, LeafChallengeRegistry.Tier(800, 500, 300, 20, 7, uint128(SIZE), 0, true));
        vm.stopPrank();
        // a challenge with the same id exists on reg2
        address w = makeAddr("w3");
        uint256 deadline = block.timestamp + 1;
        (uint8 v, bytes32 rr, bytes32 ss) = vm.sign(attesterKey, reg2.entryDigest(w, keccak256("p3"), TIER, agent, 0, deadline));
        vm.prank(w);
        reg2.enter(TIER, keccak256("p3"), agent, deadline, abi.encodePacked(rr, ss, v));
        vm.warp(block.timestamp + 8 days);
        LeafChallengeRegistry.Result memory r = _passResult(1);
        bytes memory sigForReg1 = _sign(reg.resultDigest(r));
        vm.expectRevert(LeafChallengeRegistry.BadSignature.selector);
        reg2.postResult(r, sigForReg1);
    }

    function test_entrySignatureReplay() public {
        address w = makeAddr("w4");
        bytes32 oid = keccak256("p4");
        base.mint(w, 100e18);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _sign(reg.entryDigest(w, oid, TIER, agent, 0, deadline));
        vm.startPrank(w);
        base.approve(address(reg), type(uint256).max);
        uint256 id = reg.enter(TIER, oid, agent, deadline, sig);
        vm.stopPrank();
        LeafChallengeRegistry.Result memory r = _passResult(id);
        r.passed = false;
        reg.postResult(r, _sign(reg.resultDigest(r)));
        vm.prank(w);
        vm.expectRevert(LeafChallengeRegistry.BadSignature.selector); // nonce moved on
        reg.enter(TIER, oid, agent, deadline, sig);
    }

    function test_sybilSecondChallengeSameOwnerId() public {
        address w1 = makeAddr("s1");
        address w2 = makeAddr("s2");
        base.mint(w1, 100e18);
        base.mint(w2, 100e18);
        bytes32 oid = keccak256("cluster-9");
        uint256 id = _enter(w1, oid, agent);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _sign(reg.entryDigest(w2, oid, TIER, agent, 0, deadline));
        vm.prank(w2);
        vm.expectRevert(abi.encodeWithSelector(LeafChallengeRegistry.AlreadyActive.selector, id));
        reg.enter(TIER, oid, agent, deadline, sig);
    }

    function test_sybilSameWalletOtherOwnerId() public {
        address w1 = makeAddr("s1");
        base.mint(w1, 100e18);
        uint256 id = _enter(w1, keccak256("x"), agent);
        uint256 deadline = block.timestamp + 1 hours;
        bytes memory sig = _sign(reg.entryDigest(w1, keccak256("y"), TIER, agent, 1, deadline));
        vm.prank(w1);
        vm.expectRevert(abi.encodeWithSelector(LeafChallengeRegistry.AlreadyActive.selector, id));
        reg.enter(TIER, keccak256("y"), agent, deadline, sig);
    }

    // ---------------------------------------------------------------- frozen

    function test_frozenCannotTradeEvenAfterRecovery() public {
        _buy(a, address(tokA), 1_000e18);
        ps.set(address(tokA), 0.5e18);
        a.checkRisk();
        ps.set(address(tokA), 2e18); // price recovers
        vm.prank(agent);
        vm.expectRevert(LeafFundedAccount.NotActive.selector);
        a.trade(address(venue), address(tokA), address(base), 1e18, 1, "");
        vm.expectRevert(LeafFundedAccount.NotActive.selector);
        a.payout();
    }
}
