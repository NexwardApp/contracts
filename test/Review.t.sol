// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {BaseTest} from "./Base.t.sol";

/// @notice The payout of ready coins on a new unlock request.
contract ReviewTest is BaseTest {
    address internal alice = address(0xA11CE);

    function setUp() public override {
        super.setUp();
        _bind();
    }

    /// A new unlock request first sends out coins whose seven days are already over, so they are not held for
    /// another week. Coins still waiting restart their wait with the new request.
    function test_requestUnlock_paysOutReadyCoinsFirst() public {
        uint256 got = 4_000_000e18;
        uint256 quarter = got / 4;
        _holder(alice, got);
        vm.startPrank(alice);
        locker.lock(got);
        locker.requestUnlock(quarter);
        vm.stopPrank();

        _warp(7 days);
        vm.prank(alice);
        locker.requestUnlock(quarter);
        assertEq(token.balanceOf(alice), quarter, "ready coins paid out");
        assertEq(locker.unlocking(alice), quarter, "only the new request is waiting");
        assertEq(locker.unlockAt(alice), block.timestamp + 7 days, "new wait");

        _warp(1 days);
        vm.prank(alice);
        locker.requestUnlock(quarter);
        assertEq(token.balanceOf(alice), quarter, "nothing paid before the wait is over");
        assertEq(locker.unlocking(alice), 2 * quarter, "both requests wait together");
        assertEq(token.balanceOf(address(locker)), got - quarter, "locker holds the rest");
    }
}
