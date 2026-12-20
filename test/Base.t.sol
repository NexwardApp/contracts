// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {NexwardVault} from "../src/NexwardVault.sol";
import {NexwardLocker} from "../src/NexwardLocker.sol";
import {IPonsFactory} from "../src/interfaces/IPons.sol";
import {MockCoin, MockPons} from "./mocks/MockPons.sol";

/// @dev A stand-in for Pons, a coin launched on it with the vault as its fee recipient, and the vault. `setUp`
/// leaves the vault unbound; `_bind` names the coin. The clock starts on a Wednesday in December 2026.
abstract contract BaseTest is Test {
    uint256 internal constant T0 = 1_797_400_000;
    address internal constant CAUSE = address(0xC0FFEE);

    MockPons internal pons;
    MockCoin internal token;
    NexwardVault internal vault;
    NexwardLocker internal locker;

    uint256 internal clock;

    function setUp() public virtual {
        clock = T0;
        vm.warp(clock);
        pons = new MockPons();
        token = new MockCoin();
        vault = new NexwardVault(IPonsFactory(address(pons)), CAUSE, address(this));
        pons.launch(address(token), address(0), address(vault), false);
    }

    function _bind() internal {
        vault.bind(address(token));
        locker = vault.locker();
    }

    function _warp(uint256 dt) internal {
        clock += dt;
        vm.warp(clock);
    }

    /// @dev Moves to the next week boundary if this week's run is done.
    function _toNextRun() internal {
        uint256 next = vault.epoch0() + vault.nextWeek() * 7 days;
        if (clock < next) {
            clock = next;
            vm.warp(clock);
        }
    }

    /// @dev Creator fees reaching the escrow, as a Pons fee sweep credits them.
    function _fees(uint256 amount) internal {
        vm.deal(address(this), address(this).balance + amount);
        pons.credit{value: amount}(address(vault));
    }

    /// @dev Gives `who` coins and lets the locker take them.
    function _holder(address who, uint256 amount) internal {
        token.transfer(who, amount);
        vm.prank(who);
        token.approve(address(locker), type(uint256).max);
    }
}
