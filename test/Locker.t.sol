// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {BaseTest} from "./Base.t.sol";
import {NexwardLocker} from "../src/NexwardLocker.sol";

contract LockerTest is BaseTest {
    address internal alice = address(0xA11CE);
    address internal bob = address(0xB0B);
    address internal carol = address(0xCA201);

    function setUp() public override {
        super.setUp();
        _bind();
        _holder(alice, 50_000_000e18);
        _holder(bob, 50_000_000e18);
        _holder(carol, 50_000_000e18);
    }

    function _fund(uint256 amount) internal {
        vm.deal(address(this), amount);
        vault.topUp{value: amount}();
        _toNextRun();
        vault.weekly();
    }

    function test_singleLocker_getsWholeStream() public {
        vm.prank(alice);
        locker.lock(1_000e18);
        _fund(1 ether);
        uint256 funded = locker.rewardsFunded();
        _warp(7 days);
        uint256 e = locker.earned(alice);
        assertLe(e, funded);
        assertApproxEqAbs(e, funded, 1e6);
        uint256 before = alice.balance;
        vm.prank(alice);
        locker.claim();
        assertEq(alice.balance - before, e);
        assertEq(locker.rewardsPaid(), e);
    }

    function test_twoLockers_proRata() public {
        vm.prank(alice);
        locker.lock(1_000e18);
        vm.prank(bob);
        locker.lock(3_000e18);
        _fund(4 ether);
        _warp(7 days);
        uint256 a = locker.earned(alice);
        uint256 b = locker.earned(bob);
        assertApproxEqRel(b, a * 3, 1e12);
        assertLe(a + b, locker.rewardsFunded());
    }

    function test_lateLocker_earnsOnlyItsTime() public {
        vm.prank(alice);
        locker.lock(1_000e18);
        _fund(7 ether); // 1 ether a day
        _warp(3.5 days);
        vm.prank(bob);
        locker.lock(1_000e18);
        _warp(3.5 days);
        uint256 a = locker.earned(alice);
        uint256 b = locker.earned(bob);
        uint256 f = locker.rewardsFunded();
        // alice: 3.5 days alone + 3.5 days half; bob: 3.5 days half
        assertApproxEqRel(a, (f * 3) / 4, 1e12);
        assertApproxEqRel(b, f / 4, 1e12);
    }

    function test_unlockStopsEarning_andWaitsSevenDays() public {
        vm.prank(alice);
        locker.lock(1_000e18);
        vm.prank(bob);
        locker.lock(1_000e18);
        _fund(2 ether);
        _warp(1 days);
        vm.prank(alice);
        locker.requestUnlock(1_000e18);
        uint256 frozen = locker.earned(alice);
        _warp(3 days);
        assertEq(locker.earned(alice), frozen);
        vm.prank(alice);
        vm.expectRevert(NexwardLocker.StillLocked.selector);
        locker.withdraw();
        _warp(4 days);
        uint256 bal = token.balanceOf(alice);
        vm.prank(alice);
        locker.withdraw();
        assertEq(token.balanceOf(alice), bal + 1_000e18);
        vm.prank(alice);
        vm.expectRevert(NexwardLocker.NothingUnlocking.selector);
        locker.withdraw();
    }

    function test_cancelUnlock_resumesEarning() public {
        vm.prank(alice);
        locker.lock(1_000e18);
        vm.prank(alice);
        locker.requestUnlock(400e18);
        vm.prank(alice);
        locker.cancelUnlock();
        assertEq(locker.locked(alice), 1_000e18);
        assertEq(locker.unlocking(alice), 0);
        assertEq(locker.totalLocked(), 1_000e18);
    }

    function test_noLockers_rewardIsKeptForNextStream() public {
        _fund(1 ether);
        _warp(7 days);
        assertEq(locker.rewardPerToken(), 0);
        vm.prank(alice);
        locker.lock(1_000e18);
        _fund(1 ether);
        _warp(7 days);
        // the first week's stream was unassigned and joined the second
        assertApproxEqAbs(locker.earned(alice), 2 ether, 1e6);
        assertLe(locker.earned(alice), locker.rewardsFunded());
    }

    function test_flashLock_earnsNothingRetroactive() public {
        _fund(1 ether);
        vm.prank(alice);
        locker.lock(1_000e18);
        _warp(3 days);
        // alice was alone; earns ~3/7 plus the 0 s before her lock (nothing)
        assertApproxEqRel(locker.earned(alice), (locker.rewardsFunded() * 3) / 7, 1e12);
        vm.prank(bob);
        locker.lock(1_000_000e18);
        uint256 b0 = locker.earned(bob);
        assertEq(b0, 0);
    }

    function test_onlyVaultNotifies() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vm.expectRevert(NexwardLocker.OnlyVault.selector);
        locker.notifyReward{value: 1 ether}();
    }

    function test_reverts() public {
        vm.startPrank(alice);
        vm.expectRevert(NexwardLocker.ZeroAmount.selector);
        locker.lock(0);
        vm.expectRevert(NexwardLocker.TooMuch.selector);
        locker.requestUnlock(1);
        vm.expectRevert(NexwardLocker.ZeroAmount.selector);
        locker.requestUnlock(0);
        vm.expectRevert(NexwardLocker.NothingUnlocking.selector);
        locker.cancelUnlock();
        assertEq(locker.claim(), 0);
        vm.stopPrank();
    }
}
