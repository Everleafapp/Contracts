// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IVault} from "infinity-core/src/interfaces/IVault.sol";
import {ICLPoolManager} from "infinity-core/src/pool-cl/interfaces/ICLPoolManager.sol";
import {PoolKey} from "infinity-core/src/types/PoolKey.sol";
import {PoolId} from "infinity-core/src/types/PoolId.sol";
import {LeafMirror} from "../../src/LeafMirror.sol";
import {LeafLpLocker} from "../../src/pools/LeafLpLocker.sol";
import {LeafInfinitySwapAdapter} from "../../src/adapters/LeafInfinitySwapAdapter.sol";
import {LeafPoolTwapOracle} from "../../src/oracle/LeafPoolTwapOracle.sol";
import {LeafInfinitySpotReader} from "../../src/oracle/LeafSpotReaders.sol";
import {ISpotReader} from "../../src/interfaces/ISpotReader.sol";
import {TickQuote} from "../../src/libraries/TickQuote.sol";
import {InfinitySeeding, ICLPositionManager} from "../../script/lib/InfinitySeeding.sol";

/// @notice BNB Chain fork (latest block: the public RPC keeps no archive state): seed LEAF/BNB and LEAF/USDT on
///         PancakeSwap Infinity CL, trade through our adapter, TWAP over the pool. Nothing is sent to a network.
contract PoolsBscForkTest is Test {
    ICLPositionManager constant POSM = ICLPositionManager(0x55f4c8abA71A1e923edC303eb4fEfF14608cC226);
    ICLPoolManager constant CL = ICLPoolManager(0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b);
    IVault constant VAULT = IVault(0x238a358808379702088667322f80aC48bAd5e6c4);
    address constant PERMIT2 = 0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768;
    address constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address constant USDT = 0x55d398326f99059fF775485246999027B3197955; // 18 decimals on BNB Chain

    LeafMirror leaf;
    LeafLpLocker locker;
    address treasury = makeAddr("treasury");
    address feeTo = makeAddr("feeTo");
    address trader = makeAddr("trader");
    uint256 constant PRICE = 1e13; // 0.00001 BNB per LEAF

    function setUp() public {
        vm.createSelectFork("bsc");
        assertEq(address(POSM.clPoolManager()), address(CL));
        leaf = new LeafMirror(address(this));
        locker = new LeafLpLocker(treasury, feeTo);
        leaf.mint(treasury, 10_000_000e18);
        vm.deal(treasury, 100 ether);
    }

    function _params(address quote, uint256 price, uint256 leafAmt, uint256 quoteAmt)
        internal
        view
        returns (InfinitySeeding.Params memory)
    {
        return InfinitySeeding.Params({
            positionManager: POSM,
            permit2: PERMIT2,
            leaf: address(leaf),
            quote: quote,
            quoteDecimals: 18,
            fee: 2500,
            tickSpacing: 50,
            leafPriceE18: price,
            leafAmount: leafAmt,
            quoteAmount: quoteAmt,
            lpOwner: address(locker),
            refundTo: treasury,
            maxTickDrift: 50
        });
    }

    function _seedNative() internal returns (uint256 id, uint128 liq, PoolKey memory key) {
        vm.startPrank(treasury);
        (id, liq, key) = InfinitySeeding.seed(_params(address(0), PRICE, 1_000_000e18, 10 ether));
        vm.stopPrank();
    }

    function test_seedLeafBnb() public {
        uint256 bnbBefore = treasury.balance;
        (uint256 id, uint128 liq, PoolKey memory key) = _seedNative();
        assertEq(POSM.ownerOf(id), address(locker), "LP NFT in the locker");
        assertEq(POSM.getPositionLiquidity(id), liq);
        (, int24 tick,,) = CL.getSlot0(key.toId());
        assertApproxEqRel(TickQuote.quote(tick, 1e18, false), PRICE, 0.003e18, "pool price = entered price");
        assertApproxEqRel(bnbBefore - treasury.balance, 10 ether, 0.002e18);
        assertEq(address(POSM).balance, 0);
    }

    function test_seedLeafUsdt() public {
        deal(USDT, treasury, 10_000e18);
        vm.startPrank(treasury);
        (uint256 id,, PoolKey memory key) = InfinitySeeding.seed(_params(USDT, 1e15, 1_000_000e18, 1_000e18));
        vm.stopPrank();
        assertEq(POSM.ownerOf(id), address(locker));
        (, int24 tick,,) = CL.getSlot0(key.toId());
        assertApproxEqRel(TickQuote.quote(tick, 1e18, address(leaf) < USDT), 1e15, 0.003e18);
    }

    function test_adapterAndTwap() public {
        (,, PoolKey memory key) = _seedNative();
        LeafInfinitySwapAdapter ad = new LeafInfinitySwapAdapter(VAULT, CL, WBNB);
        deal(WBNB, trader, 5 ether);
        vm.startPrank(trader);
        IERC20(WBNB).approve(address(ad), 1 ether);
        uint256 out = ad.swap(WBNB, address(leaf), 1 ether, 1, abi.encode(key));
        assertGt(out, 80_000e18);
        leaf.approve(address(ad), out);
        uint256 back = ad.swap(address(leaf), WBNB, out, 1, abi.encode(key));
        vm.stopPrank();
        assertGt(back, 0.98 ether);
        assertEq(address(ad).balance + IERC20(WBNB).balanceOf(address(ad)) + leaf.balanceOf(address(ad)), 0);

        LeafPoolTwapOracle o = new LeafPoolTwapOracle(address(this));
        LeafInfinitySpotReader reader = new LeafInfinitySpotReader(address(CL));
        o.setFeed(
            address(leaf),
            LeafPoolTwapOracle.Feed(ISpotReader(address(reader)), PoolId.unwrap(key.toId()), false, 200, 1 hours, 2 hours)
        );
        for (uint256 i; i < 7; i++) {
            vm.warp(block.timestamp + 10 minutes);
            o.poke(address(leaf));
        }
        uint256 before = o.toBase(address(leaf), 1e18);
        assertApproxEqRel(before, PRICE, 0.005e18);
        // pump with 200 BNB in one block, poke, then one block later
        address attacker = makeAddr("attacker");
        deal(WBNB, attacker, 200 ether);
        vm.startPrank(attacker);
        IERC20(WBNB).approve(address(ad), 200 ether);
        ad.swap(WBNB, address(leaf), 200 ether, 1, abi.encode(key));
        vm.stopPrank();
        o.poke(address(leaf));
        vm.warp(block.timestamp + 1);
        assertApproxEqRel(o.toBase(address(leaf), 1e18), before, 0.0005e18);
    }
}
