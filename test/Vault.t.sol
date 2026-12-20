// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {BaseTest} from "./Base.t.sol";
import {NexwardVault} from "../src/NexwardVault.sol";
import {NexwardLocker} from "../src/NexwardLocker.sol";
import {IPonsFactory} from "../src/interfaces/IPons.sol";
import {
    MockCoin,
    MockPons,
    ReenteringEscrow,
    GasBurningEscrow,
    GasBurningReadEscrow,
    MalformedEscrow
} from "./mocks/MockPons.sol";

contract RejectEth {
    bool public accept;

    function set(bool on) external {
        accept = on;
    }

    receive() external payable {
        require(accept, "no");
    }
}

contract VaultTest is BaseTest {
    address internal alice = address(0xA11CE);
    address internal mallory = address(0xBAD);

    event Bound(address indexed token, address indexed locker, bytes32 indexed poolId);
    event Claimed(uint256 amount);
    event ClaimFailed(uint256 owed);
    event Split(uint256 toCause, uint256 toPot);
    event WeeklyRun(uint256 indexed week, uint256 causePaid, uint256 potFunded);
    event CauseSendFailed(uint256 amount);

    // ------------------------------------------------------------------ deploy

    function test_deploy_wiring() public view {
        assertEq(address(vault.pons()), address(pons));
        assertEq(vault.cause(), CAUSE);
        assertEq(vault.launcher(), address(this));
        assertFalse(vault.bound());
        assertEq(address(vault.token()), address(0));
        assertEq(address(vault.locker()), address(0));
        assertEq(vault.feeRecipient(), address(0));
        assertEq(vault.claimable(), 0);
        // week boundaries fall on Mondays at 14:00 UTC
        assertEq((vault.epoch0() - 396_000) % 7 days, 0);
        assertLe(vault.epoch0(), block.timestamp);
        assertGt(vault.epoch0() + 7 days, block.timestamp);
    }

    function test_constructor_rejectsZeroAddresses() public {
        vm.expectRevert(NexwardVault.ZeroAddress.selector);
        new NexwardVault(IPonsFactory(address(0)), CAUSE, address(this));
        vm.expectRevert(NexwardVault.ZeroAddress.selector);
        new NexwardVault(IPonsFactory(address(pons)), address(0), address(this));
        vm.expectRevert(NexwardVault.ZeroAddress.selector);
        new NexwardVault(IPonsFactory(address(pons)), CAUSE, address(0));
    }

    // ------------------------------------------------------------------ bind

    function test_bind_namesTheCoinAndCreatesItsLocker() public {
        bytes32 id = pons.poolIdOf(address(token));
        vm.expectEmit(true, false, true, false);
        emit Bound(address(token), address(0), id);
        _bind();
        assertTrue(vault.bound());
        assertEq(address(vault.token()), address(token));
        assertEq(vault.ponsHook(), address(pons));
        assertEq(vault.poolId(), id);
        assertEq(vault.boundBlock(), block.number);
        assertEq(address(locker.token()), address(token));
        assertEq(locker.vault(), address(vault));
        assertEq(vault.feeRecipient(), address(vault));
    }

    function test_bind_onlyLauncherOnce() public {
        vm.prank(mallory);
        vm.expectRevert(NexwardVault.OnlyLauncher.selector);
        vault.bind(address(token));
        _bind();
        vm.expectRevert(NexwardVault.AlreadyBound.selector);
        vault.bind(address(token));
    }

    function test_bind_rejectsZeroAndCoinsNotFromPons() public {
        vm.expectRevert(NexwardVault.ZeroAddress.selector);
        vault.bind(address(0));
        MockCoin stray = new MockCoin();
        vm.expectRevert(NexwardVault.NotAPonsCoin.selector);
        vault.bind(address(stray));
        assertFalse(vault.bound());
    }

    function test_bind_rejectsCoinPairedWithAnotherAsset() public {
        MockCoin other = new MockCoin();
        pons.launch(address(other), address(0xBEEF), address(vault), false);
        vm.expectRevert(NexwardVault.NotPairedWithEther.selector);
        vault.bind(address(other));
    }

    function test_bind_rejectsCoinWhoseFeesGoElsewhere() public {
        pons.setRecipient(address(token), alice);
        vm.expectRevert(NexwardVault.FeesGoElsewhere.selector);
        vault.bind(address(token));
        // the creator moves the fees to the vault, then the bind goes through
        pons.setRecipient(address(token), address(vault));
        _bind();
    }

    function test_bind_rejectsCoinWithBuybackOn() public {
        MockCoin other = new MockCoin();
        pons.launch(address(other), address(0), address(vault), true);
        vm.expectRevert(NexwardVault.BuybackOn.selector);
        vault.bind(address(other));
    }

    function test_feeRecipient_followsThePonsRecord() public {
        _bind();
        assertEq(vault.feeRecipient(), address(vault));
        pons.setRecipient(address(token), alice);
        assertEq(vault.feeRecipient(), alice, "the view shows where Pons pays now");
    }

    // ------------------------------------------------------------------ before the bind

    function test_beforeBind_collectAndWeeklyRevert_topUpWaits() public {
        vm.expectRevert(NexwardVault.NotBound.selector);
        vault.collect();
        vm.expectRevert(NexwardVault.NotBound.selector);
        vault.weekly();
        vm.deal(address(this), 1 ether);
        vault.topUp{value: 1 ether}();
        assertEq(vault.potAccrued(), 1 ether);
        assertEq(vault.topUpTotal(), 1 ether);
    }

    function test_feesFromBeforeTheBind_arriveAfterIt() public {
        _fees(2 ether);
        assertEq(vault.claimable(), 0, "nothing is read before the bind");
        _bind();
        assertEq(vault.claimable(), 2 ether);
        vault.collect();
        assertEq(address(vault).balance, 2 ether);
        assertEq(vault.causeAccrued(), 1 ether);
        assertEq(vault.potAccrued(), 1 ether);
    }

    // ------------------------------------------------------------------ collect

    function test_collect_claimsTheEscrowAndSplitsInHalf() public {
        _bind();
        _fees(1 ether + 1);
        vm.expectEmit(false, false, false, true);
        emit Claimed(1 ether + 1);
        vm.expectEmit(false, false, false, true);
        emit Split(0.5 ether + 1, 0.5 ether);
        vm.prank(mallory);
        vault.collect();
        assertEq(pons.balanceOf(address(vault)), 0);
        assertEq(vault.claimedTotal(), 1 ether + 1);
        assertEq(vault.causeAccrued(), 0.5 ether + 1, "the odd wei goes to the cause");
        assertEq(vault.potAccrued(), 0.5 ether);
        assertEq(vault.unsplit(), 0);
        // a second collect with nothing new changes nothing
        vault.collect();
        assertEq(vault.causeAccrued() + vault.potAccrued(), 1 ether + 1);
    }

    function testFuzz_collect_everyWeiIsSplit(uint96 fees, uint96 stray) public {
        _bind();
        if (fees != 0) _fees(fees);
        if (stray != 0) {
            vm.deal(address(this), stray);
            (bool ok,) = address(vault).call{value: stray}("");
            assertTrue(ok);
        }
        vault.collect();
        uint256 total = uint256(fees) + stray;
        assertEq(vault.causeAccrued() + vault.potAccrued(), total);
        assertEq(vault.potAccrued(), total / 2);
        assertEq(address(vault).balance, total);
        assertEq(vault.claimedTotal(), fees);
    }

    function test_strayEthIsSplit() public {
        _bind();
        vm.deal(address(this), 3);
        (bool ok,) = address(vault).call{value: 3}("");
        assertTrue(ok);
        assertEq(vault.unsplit(), 3);
        vault.collect();
        assertEq(vault.causeAccrued(), 2);
        assertEq(vault.potAccrued(), 1);
        assertEq(vault.claimedTotal(), 0, "a plain transfer is not a claim");
    }

    function test_topUp_goesToPotOnly() public {
        _bind();
        vm.expectRevert(NexwardVault.ZeroAmount.selector);
        vault.topUp{value: 0}();
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        vault.topUp{value: 1 ether}();
        vault.collect();
        assertEq(vault.potAccrued(), 1 ether);
        assertEq(vault.causeAccrued(), 0);
        assertEq(vault.topUpTotal(), 1 ether);
    }

    // ------------------------------------------------------------------ an escrow that misbehaves

    function test_claimThatReverts_stopsNothing() public {
        _bind();
        _fees(1 ether);
        pons.setClaimReverts(true);
        vm.deal(address(this), 2 ether);
        vault.topUp{value: 2 ether}();

        vm.expectEmit(false, false, false, true);
        emit ClaimFailed(1 ether);
        vault.weekly();
        assertEq(vault.receipt(0).potFunded, 2 ether, "the top-up still streams");
        assertEq(vault.receipt(0).causePaid, 0);
        assertEq(vault.claimedTotal(), 0);
        assertEq(pons.balanceOf(address(vault)), 1 ether, "the balance waits in the escrow");

        pons.setClaimReverts(false);
        vault.collect();
        assertEq(vault.claimedTotal(), 1 ether);
        assertEq(vault.causeAccrued(), 0.5 ether);
    }

    function test_claimThatPaysNothing_isReported() public {
        _bind();
        _fees(1 ether);
        pons.setClaimPaysNothing(true);
        vm.expectEmit(false, false, false, true);
        emit ClaimFailed(1 ether);
        vault.collect();
        assertEq(vault.claimedTotal(), 0);
        assertEq(vault.causeAccrued() + vault.potAccrued(), 0);
    }

    function test_escrowThatBurnsGas_cannotUseUpAWeeklyRun() public {
        _bind();
        pons.setEscrow(address(new GasBurningEscrow()));
        vm.deal(address(this), 1 ether);
        vault.topUp{value: 1 ether}();
        uint256 g = gasleft();
        vault.weekly{gas: 1_500_000}();
        assertLt(g - gasleft(), 1_500_000);
        assertEq(vault.receiptCount(), 1);
        assertEq(vault.receipt(0).potFunded, 1 ether);
    }

    function test_escrowThatBurnsGasOnARead_cannotUseUpAWeeklyRun() public {
        _bind();
        pons.setEscrow(address(new GasBurningReadEscrow()));
        vm.deal(address(this), 1 ether);
        vault.topUp{value: 1 ether}();
        vault.weekly{gas: 1_500_000}();
        assertEq(vault.receipt(0).potFunded, 1 ether);
    }

    function test_escrowThatReenters_getsNowhere() public {
        _bind();
        ReenteringEscrow bad = new ReenteringEscrow();
        vm.deal(address(bad), 1 ether);
        pons.setEscrow(address(bad));
        vault.collect();
        assertEq(bad.attempts(), 3);
        assertEq(bad.entered(), 0, "every call back into the vault is refused");
        assertEq(vault.claimedTotal(), 1 ether);
        assertEq(vault.causeAccrued(), 0.5 ether);
        assertEq(vault.potAccrued(), 0.5 ether);
        assertEq(vault.receiptCount(), 0);
    }

    function test_escrowWithMalformedAnswers_readsAsNothingOwed() public {
        _bind();
        pons.setEscrow(address(new MalformedEscrow()));
        assertEq(vault.claimable(), 0);
        vault.collect();
        assertEq(vault.claimedTotal(), 0);
        // an escrow address with no code behaves the same
        pons.setEscrow(address(0xE5C));
        assertEq(vault.claimable(), 0);
        vault.collect();
        vault.weekly();
        assertEq(vault.receiptCount(), 1);
    }

    // ------------------------------------------------------------------ weekly

    function test_weekly_paysCauseAndFundsLocker() public {
        _bind();
        _holder(alice, 1_000e18);
        vm.prank(alice);
        locker.lock(1_000e18);
        _fees(4 ether);
        vm.deal(address(this), 1 ether);
        vault.topUp{value: 1 ether}();

        uint256 week = vault.currentWeek();
        vm.expectEmit(true, false, false, true);
        emit WeeklyRun(week, 2 ether, 3 ether);
        vm.prank(mallory);
        vault.weekly();

        assertEq(CAUSE.balance, 2 ether);
        assertEq(vault.causePaidTotal(), 2 ether);
        assertEq(vault.potFundedTotal(), 3 ether);
        assertEq(address(locker).balance, 3 ether);
        assertEq(locker.rewardsFunded(), 3 ether);
        assertEq(address(vault).balance, 0);
        assertEq(vault.nextWeek(), week + 1);

        NexwardVault.Receipt memory r = vault.receipt(0);
        assertEq(vault.receiptCount(), 1);
        assertEq(r.week, week);
        assertEq(r.timestamp, block.timestamp);
        assertEq(r.blockNumber, block.number);
        assertEq(r.causePaid, 2 ether);
        assertEq(r.potFunded, 3 ether);

        _warp(7 days);
        assertApproxEqAbs(locker.earned(alice), 3 ether, 1e6);
    }

    function test_weekly_oncePerWeek() public {
        _bind();
        vault.weekly();
        vm.expectRevert(NexwardVault.TooEarly.selector);
        vault.weekly();
        _toNextRun();
        _warp(1);
        vault.weekly();
        assertEq(vault.receiptCount(), 2);
        vm.expectRevert(NexwardVault.TooEarly.selector);
        vault.weekly();
    }

    function test_weekly_causeRejects_keepsAccruedAndFundsPot() public {
        RejectEth cause = new RejectEth();
        NexwardVault v = new NexwardVault(IPonsFactory(address(pons)), address(cause), address(this));
        MockCoin coin = new MockCoin();
        pons.launch(address(coin), address(0), address(v), false);
        v.bind(address(coin));
        vm.deal(address(this), 2 ether);
        pons.credit{value: 2 ether}(address(v));

        vm.expectEmit(false, false, false, true);
        emit CauseSendFailed(1 ether);
        v.weekly();
        assertEq(v.causeAccrued(), 1 ether, "kept for the next run");
        assertEq(v.causePaidTotal(), 0);
        assertEq(v.receipt(0).causePaid, 0);
        assertEq(v.receipt(0).potFunded, 1 ether);

        cause.set(true);
        clock = v.epoch0() + v.nextWeek() * 7 days;
        vm.warp(clock);
        v.weekly();
        assertEq(address(cause).balance, 1 ether);
        assertEq(v.causePaidTotal(), 1 ether);
        assertEq(v.receipt(1).causePaid, 1 ether);
    }

    /// Reward that streamed while nobody was locked waits in the locker. The next weekly run restarts it even when
    /// that week brought no fees.
    function test_weekly_weekWithoutPot_restartsWaitingReward() public {
        _bind();
        _fees(2 ether);
        vault.weekly();
        uint256 pot = vault.potFundedTotal();
        assertEq(pot, 1 ether, "first pot");

        _warp(8 days);
        assertApproxEqAbs(locker.unassignedNow(), pot, 1e6, "the whole stream passed with nobody locked");
        _holder(alice, 5_000e18);
        vm.prank(alice);
        locker.lock(5_000e18);

        vault.weekly();
        assertEq(vault.receipt(1).potFunded, 0, "no new pot this week");
        assertEq(locker.unassigned(), 0, "the waiting reward is streaming again");

        _warp(7 days);
        assertApproxEqAbs(locker.earned(alice), pot, 1e6, "the only locker earns it");
    }

    function test_weekly_emptyWeek_leavesAReceipt() public {
        _bind();
        vault.weekly();
        assertEq(vault.receiptCount(), 1);
        assertEq(vault.receipt(0).causePaid, 0);
        assertEq(vault.receipt(0).potFunded, 0);
        assertEq(locker.rewardsFunded(), 0);
    }
}
