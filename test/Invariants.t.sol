// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {BaseTest} from "./Base.t.sol";
import {NexwardVault} from "../src/NexwardVault.sol";
import {NexwardLocker} from "../src/NexwardLocker.sol";
import {MockCoin, MockPons} from "./mocks/MockPons.sol";

contract Handler is Test {
    NexwardVault internal vault;
    NexwardLocker internal locker;
    MockCoin internal token;
    MockPons internal pons;

    address[3] public actors = [address(0xA1), address(0xB2), address(0xC3)];
    uint256 public clock;

    // ghost state
    uint256 public topUps;
    uint256 public weeklyRuns;
    mapping(uint256 => uint256) public runsInWeek;
    uint256 public maxRunsInAnyWeek;
    bool public lastWasCollect;
    mapping(bytes4 => uint256) public calls;
    /// @dev Ethereum sent to the vault outside the escrow and top-ups.
    uint256 public strayEthTotal;
    /// @dev Collects and weekly runs that went through while the escrow refused to pay.
    uint256 public runsWhileEscrowOff;

    constructor(NexwardVault v, MockPons p, MockCoin t, uint256 start) {
        vault = v;
        locker = v.locker();
        token = t;
        pons = p;
        clock = start;
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % 3];
    }

    /// @dev A fee sweep on Pons: creator fees credited to the vault in the escrow.
    function fees(uint256 amount) external {
        amount = bound(amount, 1, 5 ether);
        vm.deal(address(this), amount);
        pons.credit{value: amount}(address(vault));
        lastWasCollect = false;
        calls[this.fees.selector]++;
    }

    function escrowOnOff(uint256 seed) external {
        pons.setClaimReverts(seed % 4 == 0);
        lastWasCollect = false;
        calls[this.escrowOnOff.selector]++;
    }

    function lock(uint256 seed, uint256 frac) external {
        address who = _actor(seed);
        uint256 bal = token.balanceOf(who);
        if (bal == 0) return;
        uint256 amt = (bal * bound(frac, 1, 100)) / 100;
        if (amt == 0) return;
        vm.prank(who);
        locker.lock(amt);
        lastWasCollect = false;
        calls[this.lock.selector]++;
    }

    function requestUnlock(uint256 seed, uint256 frac) external {
        address who = _actor(seed);
        uint256 l = locker.locked(who);
        // one pending request per actor, so the seven-day wait can finish and withdrawals are reached
        if (l == 0 || locker.unlocking(who) != 0) return;
        uint256 amt = (l * bound(frac, 1, 100)) / 100;
        if (amt == 0) return;
        vm.prank(who);
        locker.requestUnlock(amt);
        lastWasCollect = false;
        calls[this.requestUnlock.selector]++;
    }

    function cancelUnlock(uint256 seed) external {
        address who = _actor(seed);
        if (locker.unlocking(who) == 0) return;
        vm.prank(who);
        locker.cancelUnlock();
        lastWasCollect = false;
        calls[this.cancelUnlock.selector]++;
    }

    function withdraw(uint256 seed) external {
        address who = _actor(seed);
        if (locker.unlocking(who) == 0 || block.timestamp < locker.unlockAt(who)) return;
        vm.prank(who);
        locker.withdraw();
        lastWasCollect = false;
        calls[this.withdraw.selector]++;
    }

    function claim(uint256 seed) external {
        vm.prank(_actor(seed));
        locker.claim();
        lastWasCollect = false;
        calls[this.claim.selector]++;
    }

    function collect() external {
        vault.collect();
        if (pons.claimReverts()) runsWhileEscrowOff++;
        lastWasCollect = !pons.claimReverts();
        calls[this.collect.selector]++;
    }

    /// @dev Ethereum sent to the vault with a plain transfer.
    function strayEth(uint256 amount) external {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(this), amount);
        (bool ok,) = address(vault).call{value: amount}("");
        require(ok, "stray send");
        strayEthTotal += amount;
        lastWasCollect = false;
        calls[this.strayEth.selector]++;
    }

    function topUp(uint256 amount) external {
        amount = bound(amount, 1, 3 ether);
        vm.deal(address(this), amount);
        vault.topUp{value: amount}();
        topUps += amount;
        lastWasCollect = false;
        calls[this.topUp.selector]++;
    }

    function weekly() external {
        uint256 w = vault.currentWeek();
        try vault.weekly() {
            weeklyRuns++;
            runsInWeek[w]++;
            if (runsInWeek[w] > maxRunsInAnyWeek) maxRunsInAnyWeek = runsInWeek[w];
            if (pons.claimReverts()) runsWhileEscrowOff++;
        } catch {}
        lastWasCollect = false;
        calls[this.weekly.selector]++;
    }

    function warp(uint256 dt) external {
        clock += bound(dt, 1 minutes, 3 days);
        vm.warp(clock);
        lastWasCollect = false;
        calls[this.warp.selector]++;
    }

    function sumLockerTokens() external view returns (uint256 s) {
        for (uint256 i; i < 3; ++i) {
            s += locker.locked(actors[i]) + locker.unlocking(actors[i]);
        }
    }

    function sumLocked() external view returns (uint256 s) {
        for (uint256 i; i < 3; ++i) {
            s += locker.locked(actors[i]);
        }
    }

    function sumEarned() external view returns (uint256 s) {
        for (uint256 i; i < 3; ++i) {
            s += locker.earned(actors[i]);
        }
    }

    receive() external payable {}
}

contract InvariantTest is BaseTest {
    Handler internal handler;
    address internal constant RECEIVER = address(0xFEE);

    function setUp() public override {
        super.setUp();
        _bind();
        handler = new Handler(vault, pons, token, clock);
        uint256[3] memory holdings = [uint256(1e18), 40_000_000e18, 600_000_000e18];
        for (uint256 i; i < 3; ++i) {
            _holder(handler.actors(i), holdings[i]);
        }
        targetContract(address(handler));
        bytes4[] memory s = new bytes4[](13);
        s[0] = Handler.fees.selector;
        s[1] = Handler.fees.selector;
        s[2] = Handler.lock.selector;
        s[3] = Handler.requestUnlock.selector;
        s[4] = Handler.cancelUnlock.selector;
        s[5] = Handler.withdraw.selector;
        s[6] = Handler.claim.selector;
        s[7] = Handler.collect.selector;
        s[8] = Handler.weekly.selector;
        s[9] = Handler.warp.selector;
        s[10] = Handler.topUp.selector;
        s[11] = Handler.strayEth.selector;
        s[12] = Handler.escrowOnOff.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: s}));
    }

    /// Every wei that came in (creator fees, top-ups, stray Ethereum) is paid out, held in the
    /// vault or still waiting in the escrow.
    function invariant_ethConserved() public view {
        uint256 waiting = pons.balanceOf(address(vault));
        uint256 inflow = pons.creditedTotal() + vault.topUpTotal() + handler.strayEthTotal();
        uint256 outflow = vault.causePaidTotal() + vault.potFundedTotal();
        assertEq(inflow, outflow + address(vault).balance + waiting, "vault eth");
        assertEq(vault.claimedTotal() + waiting, pons.creditedTotal(), "claims");
        assertEq(vault.claimable(), waiting, "claimable view");
        assertGe(address(vault).balance, vault.causeAccrued() + vault.potAccrued(), "accrued covered");
        if (handler.lastWasCollect()) {
            assertEq(address(vault).balance, vault.causeAccrued() + vault.potAccrued(), "fully split");
            assertEq(waiting, 0, "escrow emptied");
        }
        assertEq(vault.topUpTotal(), handler.topUps(), "top-ups");
    }

    /// The cause was paid exactly what the receipts say, and the locker was funded exactly the pots.
    function invariant_receiptsMatchTotals() public view {
        uint256 n = vault.receiptCount();
        uint256 paid;
        uint256 pots;
        for (uint256 i; i < n; ++i) {
            NexwardVault.Receipt memory r = vault.receipt(i);
            paid += r.causePaid;
            pots += r.potFunded;
            if (i != 0) assertGt(r.week, vault.receipt(i - 1).week, "one receipt per week, in order");
        }
        assertEq(paid, vault.causePaidTotal(), "cause receipts");
        assertEq(pots, vault.potFundedTotal(), "pot receipts");
        assertEq(CAUSE.balance, vault.causePaidTotal(), "cause balance");
        assertEq(locker.rewardsFunded(), vault.potFundedTotal(), "locker funded");
        assertEq(n, handler.weeklyRuns(), "one receipt per run");
    }

    /// The locker holds exactly the locked and unlocking coins.
    function invariant_lockerTokens() public view {
        assertEq(token.balanceOf(address(locker)), handler.sumLockerTokens(), "locker tokens");
        assertEq(locker.totalLocked(), handler.sumLocked(), "total locked");
    }

    /// The locker can always pay what it owes; the only gap is rounding dust.
    function invariant_lockerSolvent() public view {
        uint256 bal = address(locker).balance;
        assertEq(locker.rewardsPaid() + bal, locker.rewardsFunded(), "locker eth");
        uint256 owed = handler.sumEarned() + locker.remainingStream() + locker.unassignedNow();
        assertLe(owed, bal, "solvent");
        assertLe(bal - owed, 1e6, "dust bound");
    }

    /// At most one weekly run per week index.
    function invariant_weeklyOncePerWeek() public view {
        assertLe(handler.maxRunsInAnyWeek(), 1);
    }

    /// The coin, the locker and the pool named at the bind never change.
    function invariant_bindIsFinal() public view {
        assertEq(address(vault.token()), address(token));
        assertEq(address(vault.locker()), address(locker));
        assertEq(vault.poolId(), pons.poolIdOf(address(token)));
    }

    /// Deterministic deep run: 4,000 weighted actions, every invariant checked every 50 steps, and proof that the run
    /// reached the states the invariants talk about.
    function test_deepRun() public {
        uint256 r = 0x5eed;
        for (uint256 i; i < 4_000; ++i) {
            r = uint256(keccak256(abi.encode(r, i)));
            uint256 k = r % 100;
            uint256 a = r >> 8;
            uint256 b = r >> 128;
            if (k < 25) handler.fees(b);
            else if (k < 40) handler.lock(a, b);
            else if (k < 47) handler.requestUnlock(a, b);
            else if (k < 50) handler.cancelUnlock(a);
            else if (k < 57) handler.withdraw(a);
            else if (k < 66) handler.claim(a);
            else if (k < 73) handler.collect();
            else if (k < 80) handler.weekly();
            else if (k < 83) handler.topUp(b);
            else if (k < 85) handler.strayEth(b);
            else if (k < 88) handler.escrowOnOff(a);
            else handler.warp(b % 12 hours);
            if (i % 50 == 0) _checkAll();
        }
        _checkAll();
        emit log_named_uint("weekly runs", handler.weeklyRuns());
        emit log_named_uint("claimed from the escrow (wei)", vault.claimedTotal());
        emit log_named_uint("cause paid (wei)", vault.causePaidTotal());
        emit log_named_uint("pot funded (wei)", vault.potFundedTotal());
        emit log_named_uint("rewards paid (wei)", locker.rewardsPaid());
        emit log_named_uint("withdrawals", handler.calls(Handler.withdraw.selector));
        emit log_named_uint("runs while the escrow refused", handler.runsWhileEscrowOff());
        assertGt(handler.weeklyRuns(), 3, "weekly runs");
        assertGt(vault.claimedTotal(), 0, "claims from the escrow");
        assertGt(vault.causePaidTotal(), 0, "cause paid");
        assertGt(locker.rewardsPaid(), 0, "claims");
        assertGt(handler.calls(Handler.withdraw.selector), 0, "withdrawals");
        assertGt(handler.strayEthTotal(), 0, "stray Ethereum");
        assertGt(handler.runsWhileEscrowOff(), 0, "runs while the escrow refused to pay");
    }

    function _checkAll() internal view {
        invariant_ethConserved();
        invariant_receiptsMatchTotals();
        invariant_lockerTokens();
        invariant_lockerSolvent();
        invariant_weeklyOncePerWeek();
        invariant_bindIsFinal();
    }
}
