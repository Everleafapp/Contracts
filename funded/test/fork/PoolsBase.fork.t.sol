// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId} from "v4-core/src/types/PoolId.sol";
import {LeafMirror} from "../../src/LeafMirror.sol";
import {LeafLpLocker} from "../../src/pools/LeafLpLocker.sol";
import {LeafV4SwapAdapter} from "../../src/adapters/LeafV4SwapAdapter.sol";
import {LeafPoolTwapOracle} from "../../src/oracle/LeafPoolTwapOracle.sol";
import {LeafV4SpotReader} from "../../src/oracle/LeafSpotReaders.sol";
import {ISpotReader} from "../../src/interfaces/ISpotReader.sol";
import {TickQuote} from "../../src/libraries/TickQuote.sol";
import {V4Seeding, IV4PositionManager} from "../../script/lib/V4Seeding.sol";

/// @notice Base mainnet fork: seed LEAF pools through the real Uniswap v4 PositionManager, trade through our
///         adapter, run the TWAP oracle on the pool and try to move it in one block. Nothing is sent to a network.
contract PoolsBaseForkTest is Test {
    using StateLibrary for IPoolManager;

    uint256 constant FORK_BLOCK = 39_000_000;
    IV4PositionManager constant POSM = IV4PositionManager(0x7C5f5A4bBd8fD63184577525326123B519429bDc);
    IPoolManager constant PM = IPoolManager(0x498581fF718922c3f8e6A244956aF099B2652b2b);
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    LeafMirror leaf;
    LeafLpLocker locker;
    address treasury = makeAddr("treasury");
    address feeTo = makeAddr("feeTo");
    address trader = makeAddr("trader");

    uint256 constant PRICE = 2e12; // 0.000002 ETH per LEAF

    function setUp() public {
        vm.createSelectFork("base", FORK_BLOCK);
        assertEq(address(POSM.poolManager()), address(PM), "PositionManager wired to the PoolManager");
        leaf = new LeafMirror(address(this)); // the test plays the NTT manager: LEAF "arrives from Solana"
        locker = new LeafLpLocker(treasury, feeTo);
        leaf.mint(treasury, 10_000_000e18);
        vm.deal(treasury, 100 ether);
    }

    function _params(address quote, uint8 qd, uint256 price, uint256 leafAmt, uint256 quoteAmt)
        internal
        view
        returns (V4Seeding.Params memory)
    {
        return V4Seeding.Params({
            positionManager: POSM,
            permit2: PERMIT2,
            leaf: address(leaf),
            quote: quote,
            quoteDecimals: qd,
            fee: 3000,
            tickSpacing: 60,
            leafPriceE18: price,
            leafAmount: leafAmt,
            quoteAmount: quoteAmt,
            lpOwner: address(locker),
            refundTo: treasury,
            maxTickDrift: 60
        });
    }

    function _seedNative() internal returns (uint256 id, uint128 liq, PoolKey memory key) {
        vm.startPrank(treasury);
        (id, liq, key) = V4Seeding.seed(_params(address(0), 18, PRICE, 1_000_000e18, 2 ether));
        vm.stopPrank();
    }

    function _priceOf(PoolKey memory key, bool leafIs0) internal view returns (uint256) {
        (, int24 tick,,) = PM.getSlot0(key.toId());
        return TickQuote.quote(tick, 1e18, leafIs0);
    }

    function test_seedLeafNative() public {
        uint256 ethBefore = treasury.balance;
        uint256 leafBefore = leaf.balanceOf(treasury);
        (uint256 id, uint128 liq, PoolKey memory key) = _seedNative();
        assertEq(POSM.ownerOf(id), address(locker), "LP NFT in the locker");
        assertEq(POSM.getPositionLiquidity(id), liq);
        assertGt(liq, 0);
        // price within one tick spacing-ish of what was entered
        uint256 p = _priceOf(key, false);
        assertApproxEqRel(p, PRICE, 0.001e18, "pool price = entered price");
        // 1M LEAF x 0.000002 = 2 ETH: both sides used almost fully, leftovers back to the treasury
        assertApproxEqRel(ethBefore - treasury.balance, 2 ether, 0.001e18);
        assertApproxEqRel(leafBefore - leaf.balanceOf(treasury), 1_000_000e18, 0.001e18);
        assertEq(address(POSM).balance, 0, "no native left in the PositionManager");
    }

    function test_seedLeafUsdc() public {
        deal(USDC, treasury, 10_000e6);
        vm.startPrank(treasury);
        // $0.001 per LEAF; 1M LEAF + 1000 USDC
        (uint256 id,, PoolKey memory key) = V4Seeding.seed(_params(USDC, 6, 1e15, 1_000_000e18, 1_000e6));
        vm.stopPrank();
        assertEq(POSM.ownerOf(id), address(locker));
        bool leafIs0 = address(leaf) < USDC;
        uint256 p = _priceOf(key, leafIs0);
        // quote at tick gives raw USDC per 1e18 LEAF; 0.001 USDC = 1000 raw
        assertApproxEqRel(p, 1000, 0.002e18);
        assertApproxEqRel(10_000e6 - IERC20(USDC).balanceOf(treasury), 1_000e6, 0.001e18);
    }

    function test_frontRunInitRefused() public {
        (PoolKey memory key,) = V4Seeding.poolKey(_params(address(0), 18, PRICE, 0, 0));
        // someone creates the pool first at 10x the price
        int24 wantTick = TickMath.getTickAtSqrtPrice(_sqrt(PRICE));
        PM.initialize(key, TickMath.getSqrtPriceAtTick(wantTick - 23_027));
        vm.expectRevert(abi.encodeWithSelector(V4Seeding.PoolPriceDrift.selector, wantTick - 23_027, wantTick));
        this.seedExt(_params(address(0), 18, PRICE, 1_000_000e18, 2 ether));
    }

    function seedExt(V4Seeding.Params memory p) external {
        V4Seeding.seed(p);
    }

    function _sqrt(uint256 price) internal pure returns (uint160) {
        return SqrtPriceHelper.f(price);
    }

    function test_adapterSwapsBothWays() public {
        (,, PoolKey memory key) = _seedNative();
        LeafV4SwapAdapter ad = new LeafV4SwapAdapter(PM, WETH);
        deal(WETH, trader, 1 ether);
        vm.startPrank(trader);
        IERC20(WETH).approve(address(ad), 0.1 ether);
        uint256 out = ad.swap(WETH, address(leaf), 0.1 ether, 1, abi.encode(key));
        assertEq(leaf.balanceOf(trader), out);
        assertGt(out, 40_000e18); // ~ 0.1 / 0.000002 = 50k minus impact and fee
        leaf.approve(address(ad), out);
        uint256 back = ad.swap(address(leaf), WETH, out, 1, abi.encode(key));
        vm.stopPrank();
        assertGt(back, 0.098 ether);
        assertEq(leaf.balanceOf(address(ad)), 0);
        assertEq(IERC20(WETH).balanceOf(address(ad)), 0);
        assertEq(address(ad).balance, 0, "adapter keeps nothing");
    }

    function test_adapterMinOut() public {
        (,, PoolKey memory key) = _seedNative();
        LeafV4SwapAdapter ad = new LeafV4SwapAdapter(PM, WETH);
        deal(WETH, trader, 1 ether);
        vm.startPrank(trader);
        IERC20(WETH).approve(address(ad), 0.1 ether);
        vm.expectRevert();
        ad.swap(WETH, address(leaf), 0.1 ether, 60_000e18, abi.encode(key));
        vm.stopPrank();
    }

    /// @notice One-block manipulation: the attacker pumps the pool ~100x and pokes the oracle in the same block.
    function test_twapResistsOneBlockManipulation() public {
        (,, PoolKey memory key) = _seedNative();
        LeafV4SpotReader reader = new LeafV4SpotReader(PM);
        LeafPoolTwapOracle o = new LeafPoolTwapOracle(address(this));
        o.setFeed(
            address(leaf),
            LeafPoolTwapOracle.Feed({
                reader: ISpotReader(address(reader)),
                poolId: PoolId.unwrap(key.toId()),
                tokenIsCurrency0: false,
                maxTickMove: 200,
                window: 1 hours,
                maxStale: 2 hours
            })
        );
        for (uint256 i; i < 7; i++) {
            vm.warp(block.timestamp + 10 minutes);
            vm.roll(block.number + 300);
            o.poke(address(leaf));
        }
        uint256 before = o.toBase(address(leaf), 1e18);
        assertApproxEqRel(before, PRICE, 0.002e18, "TWAP = seeded price");

        // attacker: buy LEAF with 50 ETH (pool has 2 ETH): spot price explodes
        LeafV4SwapAdapter ad = new LeafV4SwapAdapter(PM, WETH);
        address attacker = makeAddr("attacker");
        deal(WETH, attacker, 50 ether);
        vm.startPrank(attacker);
        IERC20(WETH).approve(address(ad), 50 ether);
        ad.swap(WETH, address(leaf), 50 ether, 1, abi.encode(key));
        vm.stopPrank();
        (, int24 spot,,) = PM.getSlot0(key.toId());
        int24 meanBefore = o.meanTick(address(leaf));
        assertGt(meanBefore - spot, 40_000, "spot moved > 40k ticks (LEAF ~50x+ dearer)");
        o.poke(address(leaf)); // same block
        assertEq(o.toBase(address(leaf), 1e18), before, "same block: TWAP unchanged");

        // one block later (2 s on Base) the record weighs 2/3600 and is clamped to 200 ticks
        vm.warp(block.timestamp + 2);
        vm.roll(block.number + 1);
        uint256 afterOne = o.toBase(address(leaf), 1e18);
        assertApproxEqRel(afterOne, before, 0.0005e18, "one block later: < 0.05 % move");
    }

    function test_lockerCollectsFeesOnly() public {
        (uint256 id, uint128 liq, PoolKey memory key) = _seedNative();
        LeafV4SwapAdapter ad = new LeafV4SwapAdapter(PM, WETH);
        deal(WETH, trader, 2 ether);
        vm.startPrank(trader);
        IERC20(WETH).approve(address(ad), 2 ether);
        uint256 got = ad.swap(WETH, address(leaf), 1 ether, 1, abi.encode(key));
        leaf.approve(address(ad), got);
        ad.swap(address(leaf), WETH, got, 1, abi.encode(key));
        vm.stopPrank();

        locker.collectFees(address(POSM), id, address(0), address(leaf));
        assertGt(feeTo.balance, 0, "ETH fees collected");
        assertGt(leaf.balanceOf(feeTo), 0, "LEAF fees collected");
        assertEq(POSM.ownerOf(id), address(locker), "NFT stays");
        assertEq(POSM.getPositionLiquidity(id), liq, "liquidity untouched");
    }
}

library SqrtPriceHelper {
    function f(uint256 price) internal pure returns (uint160) {
        return SqrtPriceWrap.fromPrice(price);
    }
}

import {SqrtPrice} from "../../src/libraries/SqrtPrice.sol";

library SqrtPriceWrap {
    function fromPrice(uint256 price) internal pure returns (uint160) {
        return SqrtPrice.fromPrice(price, false, 18, 18);
    }
}
