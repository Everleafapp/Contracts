// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {LeafFundedAccount} from "../../src/funded/LeafFundedAccount.sol";
import {FundedBase} from "../utils/FundedBase.sol";
import {MockToken, MockPriceSource, MockAdapter} from "../utils/Mocks.sol";

/// @dev Drives one funded account through random trades, price moves, freezes, unwinds, payouts and settlement.
contract FundedHandler is Test {
    LeafFundedAccount public a;
    MockPriceSource ps;
    MockAdapter venue;
    MockToken base;
    address agent;
    address keeper;
    address[4] toks;

    uint256 public frozenTradeSuccesses;
    uint256 public expectedOwnerPaid;
    uint256 public expectedTreasuryProfit;
    uint256 public payouts;
    uint16 public shareBps;

    constructor(LeafFundedAccount a_, MockPriceSource ps_, MockAdapter v_, MockToken base_, address agent_, address keeper_, address[4] memory toks_, uint16 share_) {
        a = a_;
        ps = ps_;
        venue = v_;
        base = base_;
        agent = agent_;
        keeper = keeper_;
        toks = toks_;
        shareBps = share_;
    }

    function trade(uint256 tokSeed, uint256 amount, bool buy) external {
        address t = toks[tokSeed % 4];
        bool wasActive = a.state() == LeafFundedAccount.State.Active;
        address tin = buy ? address(base) : t;
        address tout = buy ? t : address(base);
        uint256 bal = MockToken(tin).balanceOf(address(a));
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        vm.prank(agent);
        try a.trade(address(venue), tin, tout, amount, 1, "") {
            if (!wasActive) frozenTradeSuccesses++;
        } catch {}
    }

    /// @dev The agent sells everything back to the base coin (so payouts can happen).
    function flatten() external {
        bool wasActive = a.state() == LeafFundedAccount.State.Active;
        address[] memory held = a.heldTokens();
        for (uint256 i; i < held.length; i++) {
            uint256 bal = MockToken(held[i]).balanceOf(address(a));
            vm.prank(agent);
            try a.trade(address(venue), held[i], address(base), bal, 1, "") {
                if (!wasActive) frozenTradeSuccesses++;
            } catch {}
        }
    }

    function movePrice(uint256 tokSeed, uint256 bps) external {
        address t = toks[tokSeed % 4];
        bps = bound(bps, 5_000, 15_000); // -50 % .. +50 %
        uint256 p = ps.price(t) * bps / 10_000;
        if (p < 1e12) p = 1e12;
        if (p > 1e24) p = 1e24;
        ps.set(t, p);
    }

    function warp(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1, 3 days));
    }

    function check() external {
        try a.checkRisk() {} catch {}
    }

    function unwindAll() external {
        if (a.state() != LeafFundedAccount.State.Frozen) return;
        address[] memory held = a.heldTokens();
        for (uint256 i; i < held.length; i++) {
            uint256 bal = MockToken(held[i]).balanceOf(address(a));
            vm.prank(keeper);
            try a.unwind(address(venue), held[i], bal, 1, "") {} catch {}
        }
    }

    function settle() external {
        if (a.state() != LeafFundedAccount.State.Frozen || a.heldTokens().length != 0) return;
        uint256 bal = base.balanceOf(address(a));
        uint256 pr = a.principal();
        a.settle();
        if (bal > pr) {
            uint256 o = (bal - pr) * shareBps / 10_000;
            expectedOwnerPaid += o;
            expectedTreasuryProfit += bal - pr - o;
        }
    }

    function payout() external {
        if (a.state() != LeafFundedAccount.State.Active || a.heldTokens().length != 0) return;
        uint256 bal = base.balanceOf(address(a));
        uint256 pr = a.principal();
        try a.payout() {
            uint256 o = (bal - pr) * shareBps / 10_000;
            expectedOwnerPaid += o;
            expectedTreasuryProfit += bal - pr - o;
            payouts++;
        } catch {}
    }
}

contract FundedInvariantTest is FundedBase {
    FundedHandler h;
    LeafFundedAccount acct;
    uint256 stakeAtOpen;
    uint256 baseTotal;

    function setUp() public override {
        super.setUp();
        acct = _openAccount();
        stakeAtOpen = 1_000_000e18;
        h = new FundedHandler(
            acct, ps, venue, base, agent, keeper, [address(tokA), address(tokB), address(tokC), address(tokD)], 8_000
        );
        vm.prank(admin);
        factory.setKeeper(address(h), true);
        targetContract(address(h));
        baseTotal = base.totalSupply();
    }

    /// Principal never leaves to the agent: the agent never holds base or any traded token.
    function invariant_agentGetsNothing() public view {
        assertEq(base.balanceOf(agent), 0);
        assertEq(tokA.balanceOf(agent) + tokB.balanceOf(agent) + tokC.balanceOf(agent) + tokD.balanceOf(agent), 0);
        assertEq(stakeTok.balanceOf(agent), 0);
    }

    /// Frozen (or closed) accounts cannot trade.
    function invariant_frozenCannotTrade() public view {
        assertEq(h.frozenTradeSuccesses(), 0);
    }

    /// Slashing never exceeds the stake (nor the part locked behind this account).
    function invariant_slashBounded() public view {
        uint256 slashed = stakeTok.balanceOf(treasury);
        assertLe(slashed, acct.stakeLocked());
        (uint256 active, uint256 locked, uint256 unb,) = pool.stakes(ownerW);
        assertEq(active + unb + slashed, stakeAtOpen);
        assertLe(locked, active);
    }

    /// Profit split sums: the owner got exactly floor(profit x 80 %) of every payout, the treasury the rest.
    function invariant_profitSplitSums() public view {
        assertEq(acct.paidToOwner(), h.expectedOwnerPaid());
        assertEq(base.balanceOf(ownerW) - (1_000e18 - 10e18), h.expectedOwnerPaid());
    }

    /// Allocation accounting and limits.
    function invariant_capsAndPositions() public view {
        assertLe(factory.totalAllocated(), factory.totalCap());
        (, uint8 maxOpen,,) = factory.risk();
        assertLe(acct.heldTokens().length, maxOpen);
        if (acct.state() == LeafFundedAccount.State.Closed) {
            assertEq(base.balanceOf(address(acct)), 0);
            assertEq(factory.totalAllocated(), 0);
        }
    }

    /// No base is created or destroyed: it only moves between the account, venue, treasury and owner.
    function invariant_baseConserved() public view {
        assertEq(base.totalSupply(), baseTotal);
    }
}
