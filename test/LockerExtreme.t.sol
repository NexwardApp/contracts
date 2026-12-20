// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {NexwardLocker} from "../src/NexwardLocker.sol";
import {MockCoin} from "./mocks/MockPons.sol";

/// @notice The locker on its own, with this contract standing in for the vault so that rewards can arrive at any
/// time and in any size, which is stricter than the vault's once-a-week rule. Holders sit at the extremes: one wei,
/// 1e9 wei and the rest of the supply.
contract LockerExtremeTest is Test {
    MockCoin internal token;
    NexwardLocker internal locker;
    address[3] internal users = [address(0x1001), address(0x1002), address(0x1003)];
    uint256 internal clock;
    uint256 internal funded;
    uint256 internal updates;

    function setUp() public {
        clock = 1_797_400_000;
        vm.warp(clock);
        token = new MockCoin();
        locker = new NexwardLocker(IERC20(address(token)), address(this));
        token.transfer(users[0], 1);
        token.transfer(users[1], 1e9);
        token.transfer(users[2], token.balanceOf(address(this)));
        for (uint256 i; i < 3; ++i) {
            vm.prank(users[i]);
            token.approve(address(locker), type(uint256).max);
        }
        vm.deal(address(this), 1e28);
    }

    function _owed() internal view returns (uint256 s) {
        for (uint256 i; i < 3; ++i) {
            s += locker.earned(users[i]);
        }
        s += locker.remainingStream() + locker.unassignedNow();
    }

    function _step(uint256 r) internal {
        uint256 k = r % 9;
        address u = users[(r >> 8) % 3];
        uint256 x = r >> 16;
        if (k == 0) {
            uint256 b = token.balanceOf(u);
            if (b == 0) return;
            vm.prank(u);
            locker.lock((x & 1) == 0 ? b : 1 + (x % b));
        } else if (k == 1) {
            uint256 l = locker.locked(u);
            if (l == 0) return;
            vm.prank(u);
            locker.requestUnlock((x & 1) == 0 ? l : 1 + (x % l));
        } else if (k == 2) {
            if (locker.unlocking(u) == 0) return;
            vm.prank(u);
            locker.cancelUnlock();
        } else if (k == 3) {
            if (locker.unlocking(u) == 0 || block.timestamp < locker.unlockAt(u)) return;
            vm.prank(u);
            locker.withdraw();
            return;
        } else if (k == 4) {
            vm.prank(u);
            locker.claim();
        } else if (k == 5) {
            uint256[6] memory amounts = [uint256(1), 7, 1e9, 1e18, 1e24, 1e26];
            uint256 v = amounts[x % 6];
            if (address(this).balance < v) return;
            funded += v;
            locker.notifyReward{value: v}();
        } else if (k == 6) {
            uint256[7] memory steps = [uint256(1), 13, 1 hours, 3.5 days, 7 days, 30 days, 365 days];
            clock += steps[x % 7];
            vm.warp(clock);
            return;
        } else if (k == 7) {
            uint256 finish = locker.periodFinish();
            if (finish <= clock) return;
            clock = (x & 1) == 0 ? finish : finish - 1;
            vm.warp(clock);
            return;
        } else {
            clock += 1 + (x % 10 days);
            vm.warp(clock);
            return;
        }
        updates++;
    }

    /// The locker never owes more Ethereum than it holds, every final claim is paid, and what rounding leaves behind
    /// stays within a few wei per accounting update.
    function testFuzz_lockerStaysSolventAtTheExtremes(uint256 seed) public {
        uint256 r = seed;
        for (uint256 i; i < 80; ++i) {
            r = uint256(keccak256(abi.encode(r, i)));
            _step(r);
            assertLe(_owed(), address(locker).balance, "owes more than it holds");
        }
        uint256 finish = locker.periodFinish();
        clock = (finish > clock ? finish : clock) + 1;
        vm.warp(clock);
        for (uint256 i; i < 3; ++i) {
            vm.prank(users[i]);
            locker.claim();
        }
        assertEq(locker.rewardsFunded(), funded, "funded total");
        assertEq(locker.rewardsPaid() + address(locker).balance, funded, "paid plus held");
        uint256 dust = address(locker).balance - locker.unassignedNow();
        assertLe(dust, updates * 3 + 16, "rounding dust per update");
    }

    /// A holder of 1e9 wei beside the whole supply still earns its share to within one wei.
    function test_smallHolderBesideTheWholeSupply() public {
        vm.prank(users[1]);
        locker.lock(1e9);
        uint256 whale = token.balanceOf(users[2]);
        vm.prank(users[2]);
        locker.lock(whale);
        vm.prank(users[0]);
        locker.lock(1);
        funded = 1e26;
        locker.notifyReward{value: funded}();
        vm.warp(clock + 7 days);
        uint256 total = locker.totalLocked();
        uint256 small = locker.earned(users[1]);
        uint256 big = locker.earned(users[2]);
        assertApproxEqAbs(small, (funded * 1e9) / total, 1, "small holder");
        assertApproxEqAbs(big, (funded * whale) / total, 2, "largest holder");
        assertLe(locker.earned(users[0]) + small + big, funded, "never more than funded");
    }

    /// A pot of one wei shared by the whole supply pays at most that wei.
    function test_oneWeiPot() public {
        uint256 whale = token.balanceOf(users[2]);
        vm.prank(users[2]);
        locker.lock(whale);
        locker.notifyReward{value: 1}();
        vm.warp(clock + 7 days);
        assertLe(locker.earned(users[2]), 1, "at most the pot");
    }
}
