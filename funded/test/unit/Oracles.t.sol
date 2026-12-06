// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LeafPoolTwapOracle} from "../../src/oracle/LeafPoolTwapOracle.sol";
import {LeafFixedPriceOracle} from "../../src/oracle/LeafFixedPriceOracle.sol";
import {ISpotReader} from "../../src/interfaces/ISpotReader.sol";
import {TickQuote} from "../../src/libraries/TickQuote.sol";
import {SqrtPrice} from "../../src/libraries/SqrtPrice.sol";
import {MockSpotReader} from "../utils/Mocks.sol";

contract OraclesTest is Test {
    LeafPoolTwapOracle o;
    MockSpotReader r;
    address tok = address(0x7071);

    function setUp() public {
        vm.warp(1_800_000_000);
        o = new LeafPoolTwapOracle(address(this));
        r = new MockSpotReader();
        r.set(1000);
        o.setFeed(tok, LeafPoolTwapOracle.Feed(ISpotReader(address(r)), bytes32(0), false, 200, 7 days, 1 days));
    }

    function _pokeEvery(uint256 step, uint256 n) internal {
        for (uint256 i; i < n; i++) {
            vm.warp(block.timestamp + step);
            o.poke(tok);
        }
    }

    function test_notEnoughHistory() public {
        _pokeEvery(1 hours, 20);
        vm.expectRevert();
        o.meanTick(tok);
    }

    function test_constantPrice() public {
        _pokeEvery(12 hours, 15);
        assertEq(o.meanTick(tok), 1000);
        assertEq(o.toBase(tok, 1e18), TickQuote.quote(1000, 1e18, false));
        assertEq(o.fromBase(tok, 1e18), TickQuote.quote(1000, 1e18, true));
    }

    function test_clampPerPoke() public {
        _pokeEvery(12 hours, 15);
        r.set(50_000);
        vm.warp(block.timestamp + 1);
        o.poke(tok);
        LeafPoolTwapOracle.Observation memory last = o.observation(tok, o.observationCount(tok) - 1);
        assertEq(last.tick, 1200, "moved by maxTickMove only");
    }

    function test_samePokeSameSecondIgnored() public {
        _pokeEvery(12 hours, 15);
        uint256 n = o.observationCount(tok);
        r.set(5000);
        o.poke(tok);
        o.poke(tok);
        // this second already has a record (from _pokeEvery's last poke): ignored
        assertEq(o.observationCount(tok), n);
    }

    function test_stale() public {
        _pokeEvery(12 hours, 15);
        vm.warp(block.timestamp + 1 days + 1);
        vm.expectRevert(abi.encodeWithSelector(LeafPoolTwapOracle.Stale.selector, 1 days + 1));
        o.toBase(tok, 1e18);
    }

    function test_negativeTicksRoundDown() public {
        r.set(-1001);
        o.setFeed(tok, LeafPoolTwapOracle.Feed(ISpotReader(address(r)), bytes32(0), false, 200, 3, 1 days));
        vm.warp(block.timestamp + 1);
        r.set(-1000);
        o.poke(tok); // records -1000 from now
        vm.warp(block.timestamp + 2);
        // window 3 s: 1 s at -1001 and 2 s at -1000 = -3001 / 3 = -1000.33 -> floor -1001
        assertEq(o.meanTick(tok), -1001);
    }

    function test_setFeedResetsHistory() public {
        _pokeEvery(12 hours, 15);
        o.setFeed(tok, LeafPoolTwapOracle.Feed(ISpotReader(address(r)), bytes32(0), false, 200, 7 days, 1 days));
        vm.expectRevert();
        o.meanTick(tok);
    }

    function test_onlyOwnerSetsFeed() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        o.setFeed(tok, LeafPoolTwapOracle.Feed(ISpotReader(address(r)), bytes32(0), false, 200, 7 days, 1 days));
    }

    /// @notice Attack: push the pool as far as possible for one block every hour for a whole day. The 7-day mean
    ///         moves by at most maxTickMove x (attack seconds / window) per poke, compounding only through the clamp.
    function test_pumpForADayBarelyMoves() public {
        _pokeEvery(1 hours, 7 * 24 + 1);
        int24 m0 = o.meanTick(tok);
        for (uint256 i; i < 24; i++) {
            r.set(TickMath.MIN_TICK + 10); // LEAF 1e30x dearer in base terms (tokenIsCurrency0 = false)
            vm.warp(block.timestamp + 1 hours);
            o.poke(tok);
            r.set(1000); // arbitrage puts it back next block
            vm.warp(block.timestamp + 2);
            o.poke(tok);
        }
        int24 m1 = o.meanTick(tok);
        assertLe(m0 - m1, 2, "a day of one-block pumps moves the 7-day mean by <= 2 ticks");
    }

    function testFuzz_meanWithinRecordedRange(int24 a, int24 b, uint32 dt) public {
        a = int24(bound(a, -800_000, 800_000));
        b = int24(bound(b, -800_000, 800_000));
        dt = uint32(bound(dt, 1, 7 days));
        r.set(a);
        o.setFeed(tok, LeafPoolTwapOracle.Feed(ISpotReader(address(r)), bytes32(0), false, 887_272, 7 days, 30 days));
        vm.warp(block.timestamp + dt);
        r.set(b);
        o.poke(tok);
        vm.warp(block.timestamp + 7 days);
        int24 m = o.meanTick(tok);
        int24 lo = a < b ? a : b;
        int24 hi = a < b ? b : a;
        assertGe(m, lo - 1);
        assertLe(m, hi);
    }

    // ---------------------------------------------------------------- fixed price

    function test_fixedOracle() public {
        LeafFixedPriceOracle f = new LeafFixedPriceOracle(address(this));
        vm.expectRevert(abi.encodeWithSelector(LeafFixedPriceOracle.NoPrice.selector, tok));
        f.toBase(tok, 1);
        f.setPrice(tok, 2e18, 1 hours);
        assertEq(f.toBase(tok, 3e18), 6e18);
        assertEq(f.fromBase(tok, 1), 1, "rounds up");
        vm.warp(block.timestamp + 1 hours + 1);
        vm.expectRevert(abi.encodeWithSelector(LeafFixedPriceOracle.Expired.selector, tok, 1 hours + 1));
        f.toBase(tok, 1);
        vm.prank(address(0xBEEF));
        vm.expectRevert();
        f.setPrice(tok, 1, 1);
    }

    // ---------------------------------------------------------------- entered price -> pool price

    function testFuzz_sqrtPriceRoundTrip(uint256 priceE18, uint8 qd, bool leafIs0) public pure {
        qd = uint8(bound(qd, 6, 18));
        // from 1e-12 to 1e6 quote per LEAF
        priceE18 = bound(priceE18, 1e6, 1e24);
        uint160 s = SqrtPrice.fromPrice(priceE18, leafIs0, 18, qd);
        int24 tick = TickMath.getTickAtSqrtPrice(s);
        // value of 1 LEAF (1e18 raw) at that tick, in quote raw, back to E18 human units
        uint256 rawQuote = TickQuote.quote(tick, 1e18, leafIs0);
        uint256 back = rawQuote * 1e18 / 10 ** qd;
        // one tick is 0.01 %; plus integer rounding of small raw amounts
        uint256 tol = priceE18 / 5000 + 1e18 / 10 ** qd + 1;
        assertApproxEqAbs(back, priceE18, tol);
    }
}
