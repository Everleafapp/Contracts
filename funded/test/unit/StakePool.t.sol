// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {LeafStakePool} from "../../src/funded/LeafStakePool.sol";
import {FundedBase} from "../utils/FundedBase.sol";
import {MockToken} from "../utils/Mocks.sol";

contract StakePoolTest is FundedBase {
    function test_stakeTokenRules() public {
        // a fresh pool: token changeable while empty, then final
        LeafStakePool p = new LeafStakePool(admin, treasury);
        MockToken t2 = new MockToken("T2");
        vm.startPrank(admin);
        p.setStakeToken(address(stakeTok), false);
        p.setStakeToken(address(t2), true); // LEAF launch day
        vm.expectRevert(LeafStakePool.StakeTokenIsFinal.selector);
        p.setStakeToken(address(stakeTok), true);
        vm.stopPrank();
    }

    function test_cannotSwitchTokenWhileStaked() public {
        _stake(100e18);
        vm.prank(admin);
        vm.expectRevert(LeafStakePool.PoolNotEmpty.selector);
        pool.setStakeToken(address(tokA), true);
    }

    function test_onlyAdmin() public {
        vm.expectRevert();
        pool.setStakeToken(address(tokA), true);
        vm.expectRevert();
        pool.setPriceSource(address(0));
        vm.expectRevert();
        pool.setRegistry(address(this));
    }

    function test_stakeUnbondWithdraw() public {
        _stake(1_000e18);
        assertEq(pool.freeStake(ownerW), 1_000e18);
        assertEq(pool.stakeValue(ownerW), 10e18); // 0.01 base each
        vm.startPrank(ownerW);
        pool.requestUnstake(400e18);
        vm.expectRevert();
        pool.withdraw();
        vm.warp(block.timestamp + 14 days);
        uint256 b = stakeTok.balanceOf(ownerW);
        pool.withdraw();
        vm.stopPrank();
        assertEq(stakeTok.balanceOf(ownerW) - b, 400e18);
        (uint256 active,, uint256 unb,) = pool.stakes(ownerW);
        assertEq(active, 600e18);
        assertEq(unb, 0);
        assertEq(pool.totalActive(), 600e18);
    }

    function test_unbondingDelayCapped() public {
        vm.prank(admin);
        vm.expectRevert(LeafStakePool.DelayTooLong.selector);
        pool.setUnbondingDelay(91 days);
    }

    function test_lockedStakeCannotUnbond() public {
        _openAccount(); // locks stake behind the account
        uint256 free = pool.freeStake(ownerW);
        (, uint256 locked,,) = pool.stakes(ownerW);
        assertGt(locked, 0);
        vm.prank(ownerW);
        vm.expectRevert(abi.encodeWithSelector(LeafStakePool.InsufficientFree.selector, free, free + 1));
        pool.requestUnstake(free + 1);
    }

    function test_onlyAccountsSlashOrUnlock() public {
        _stake(1_000e18);
        vm.expectRevert(abi.encodeWithSelector(LeafStakePool.NotAccount.selector, address(this)));
        pool.slash(ownerW, 1);
        vm.expectRevert(abi.encodeWithSelector(LeafStakePool.NotAccount.selector, address(this)));
        pool.unlock(ownerW, 1);
        vm.expectRevert(abi.encodeWithSelector(LeafStakePool.NotAccount.selector, address(this)));
        pool.lock(ownerW, address(this), 1);
    }

    function test_slashReachesUnbonding() public {
        _stake(1_000e18);
        vm.prank(ownerW);
        pool.requestUnstake(700e18); // tries to run
        vm.mockCall(address(factory), abi.encodeWithSignature("isAccount(address)", address(this)), abi.encode(true));
        uint256 taken = pool.slash(ownerW, 900e18);
        assertEq(taken, 900e18);
        assertEq(stakeTok.balanceOf(treasury), 900e18);
        (uint256 active,, uint256 unb,) = pool.stakes(ownerW);
        assertEq(active, 0);
        assertEq(unb, 100e18);
    }

    /// @notice Slashing never takes more than the owner has, whatever is asked.
    function testFuzz_slashNeverExceedsStake(uint256 staked, uint256 unbond, uint256 ask) public {
        staked = bound(staked, 1, 10_000_000e18);
        unbond = bound(unbond, 0, staked);
        _stake(staked);
        if (unbond > 0) {
            vm.prank(ownerW);
            pool.requestUnstake(unbond);
        }
        vm.mockCall(address(factory), abi.encodeWithSignature("isAccount(address)", address(this)), abi.encode(true));
        uint256 taken = pool.slash(ownerW, ask);
        assertLe(taken, staked);
        assertEq(taken, ask < staked ? ask : staked);
        (uint256 active, uint256 locked, uint256 unb,) = pool.stakes(ownerW);
        assertEq(active + unb + taken, staked);
        assertLe(locked, active);
        assertEq(stakeTok.balanceOf(address(pool)), pool.totalActive() + pool.totalUnbonding());
    }
}
