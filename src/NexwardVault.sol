// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPonsFactory, IPonsHook, IPonsEscrow} from "./interfaces/IPons.sol";
import {NexwardLocker} from "./NexwardLocker.sol";

/// @title NexwardVault
/// @notice The fee wallet of the Nexward coin. The coin is launched on Pons with this contract as its creator fee
/// recipient, so the creator's share of every trade is credited to this address in the Pons escrow. Anyone can pull
/// it in with `collect`. Every Ethereum that arrives here is split: half to the cause, half to the weekly pot. Once
/// a week anyone can run `weekly`, which pays the cause and starts the next stream in the locker.
/// @dev The only privileged act is `bind`, once, by `launcher`: it names the coin and creates its locker, and it
/// goes through only while the coin's fees are paid to this contract with the buyback off. The vault has no function
/// that moves the fee recipient or switches the buyback on, so it cannot send the fees anywhere else.
contract NexwardVault {
    uint256 public constant WEEK = 7 days;
    /// @dev Monday 1970-01-05 14:00 UTC; week boundaries fall on Mondays at 14:00 UTC.
    uint256 public constant MONDAY_1400 = 396_000;
    /// @dev Gas given to the two calls into Pons, so that neither can use up a weekly run.
    uint256 private constant READ_GAS = 60_000;
    uint256 private constant CLAIM_GAS = 500_000;

    IPonsFactory public immutable pons;
    address public immutable cause;
    address public immutable launcher;
    uint256 public immutable epoch0;

    /// @notice The coin, its locker, and where the coin trades. All unset until `bind`.
    IERC20 public token;
    NexwardLocker public locker;
    address public ponsHook;
    bytes32 public poolId;
    uint64 public boundBlock;

    /// @notice One record per weekly run, so the site reads the payout history without scanning logs.
    struct Receipt {
        uint64 week;
        uint64 timestamp;
        /// @dev The L2 block number (ArbSys on Robinhood Chain), so the run's transaction can be found with one getLogs.
        uint64 blockNumber;
        uint128 causePaid;
        uint128 potFunded;
    }

    Receipt[] internal _receipts;
    uint256 public nextWeek;

    uint256 public causeAccrued;
    uint256 public potAccrued;
    uint256 public causePaidTotal;
    uint256 public potFundedTotal;
    uint256 public topUpTotal;
    /// @notice Every Ethereum that came out of the Pons escrow, in wei.
    uint256 public claimedTotal;

    bool private transient _entered;

    event Bound(address indexed token, address indexed locker, bytes32 indexed poolId);
    event Claimed(uint256 amount);
    event ClaimFailed(uint256 owed);
    event Split(uint256 toCause, uint256 toPot);
    event TopUp(address indexed from, uint256 amount);
    event WeeklyRun(uint256 indexed week, uint256 causePaid, uint256 potFunded);
    event CauseSendFailed(uint256 amount);

    error OnlyLauncher();
    error AlreadyBound();
    error NotBound();
    error NotAPonsCoin();
    error NotPairedWithEther();
    error FeesGoElsewhere();
    error BuybackOn();
    error TooEarly();
    error ZeroAmount();
    error Reentrancy();
    error ZeroAddress();

    constructor(IPonsFactory pons_, address cause_, address launcher_) {
        if (address(pons_) == address(0) || cause_ == address(0) || launcher_ == address(0)) revert ZeroAddress();
        pons = pons_;
        cause = cause_;
        launcher = launcher_;
        epoch0 = block.timestamp - ((block.timestamp - MONDAY_1400) % WEEK);
    }

    modifier nonReentrant() {
        if (_entered) revert Reentrancy();
        _entered = true;
        _;
        _entered = false;
    }

    /// @dev Escrow payouts and plain transfers land here; `collect` splits them.
    receive() external payable {}

    // ------------------------------------------------------------------ views

    function bound() public view returns (bool) {
        return address(token) != address(0);
    }

    function currentWeek() public view returns (uint256) {
        return (block.timestamp - epoch0) / WEEK;
    }

    /// @notice Ethereum in the vault not yet split.
    function unsplit() public view returns (uint256) {
        return address(this).balance - causeAccrued - potAccrued;
    }

    /// @notice Where Pons pays the coin's creator fees right now. The zero address before `bind`.
    function feeRecipient() external view returns (address recipient) {
        if (!bound()) return address(0);
        (,,,, recipient,,,,,,,,) = IPonsHook(ponsHook).launches(poolId);
    }

    /// @notice Ethereum credited to this contract in the Pons escrow and not pulled in yet.
    function claimable() external view returns (uint256) {
        if (!bound()) return 0;
        (, uint256 owed) = _owed();
        return owed;
    }

    // ------------------------------------------------------------------ bind

    /// @notice Names the coin and creates its locker. Once, by the launcher, and only for a coin launched on Pons
    /// against Ethereum whose creator fees are paid to this contract with the buyback off.
    function bind(address coin) external nonReentrant {
        if (msg.sender != launcher) revert OnlyLauncher();
        if (bound()) revert AlreadyBound();
        if (coin == address(0)) revert ZeroAddress();

        IPonsFactory.LaunchedToken memory l = pons.getLaunchedToken(coin);
        if (!l.exists || l.token != coin) revert NotAPonsCoin();
        if (l.pairToken != address(0)) revert NotPairedWithEther();

        address hook_ = pons.hookOf(coin);
        // Ethereum is the zero address, so it is always the pool's first currency.
        bytes32 id = keccak256(abi.encode(address(0), coin, l.poolFee, l.tickSpacing, hook_));
        (bool registered,, address memecoin,, address recipient,,,,,,, bool buybackEnabled,) =
            IPonsHook(hook_).launches(id);
        if (!registered || memecoin != coin) revert NotAPonsCoin();
        if (recipient != address(this)) revert FeesGoElsewhere();
        if (buybackEnabled) revert BuybackOn();

        token = IERC20(coin);
        ponsHook = hook_;
        poolId = id;
        boundBlock = _l2Block();
        locker = new NexwardLocker(IERC20(coin), address(this));
        emit Bound(coin, address(locker), id);
    }

    // ------------------------------------------------------------------ fees

    /// @notice Anyone: pulls this contract's balance out of the Pons escrow and splits every new Ethereum here, half
    /// to the cause and half to the pot.
    function collect() external nonReentrant {
        _collect();
    }

    function _collect() private {
        if (!bound()) revert NotBound();
        _claim();
        uint256 fresh = address(this).balance - causeAccrued - potAccrued;
        if (fresh != 0) {
            uint256 toPot = fresh / 2;
            uint256 toCause = fresh - toPot;
            potAccrued += toPot;
            causeAccrued += toCause;
            emit Split(toCause, toPot);
        }
    }

    /// @dev The escrow of the coin's own hook and what it owes this contract. Read with plain calls and a gas limit,
    /// so that an answer that is missing or malformed reads as nothing owed.
    function _owed() private view returns (address escrow, uint256 owed) {
        (bool ok, bytes memory ret) = ponsHook.staticcall{gas: READ_GAS}(abi.encodeCall(IPonsHook.feeEscrow, ()));
        if (!ok || ret.length != 32) return (address(0), 0);
        escrow = address(uint160(abi.decode(ret, (uint256))));
        (ok, ret) = escrow.staticcall{gas: READ_GAS}(abi.encodeCall(IPonsEscrow.balanceOf, (address(this))));
        if (!ok || ret.length != 32) return (escrow, 0);
        owed = abi.decode(ret, (uint256));
    }

    /// @dev Asks the escrow for this contract's whole balance. A claim that fails is reported and leaves the balance
    /// in the escrow for a later call; it never stops a split or a weekly run.
    function _claim() private {
        (address escrow, uint256 owed) = _owed();
        if (owed == 0) return;
        uint256 before = address(this).balance;
        (bool ok,) = escrow.call{gas: CLAIM_GAS}(abi.encodeCall(IPonsEscrow.claim, ()));
        uint256 got = address(this).balance - before;
        if (ok && got != 0) {
            claimedTotal += got;
            emit Claimed(got);
        } else {
            emit ClaimFailed(owed);
        }
    }

    /// @notice Anyone: adds Ethereum to the next weekly stream of the pot.
    function topUp() external payable nonReentrant {
        if (msg.value == 0) revert ZeroAmount();
        potAccrued += msg.value;
        topUpTotal += msg.value;
        emit TopUp(msg.sender, msg.value);
    }

    /// @notice Anyone, once per week (Mondays 14:00 UTC boundaries): collect, pay the cause, fund the pot's next stream.
    function weekly() external nonReentrant {
        if (!bound()) revert NotBound();
        uint256 week = currentWeek();
        if (week < nextWeek) revert TooEarly();
        nextWeek = week + 1;
        _collect();

        uint256 paid = causeAccrued;
        if (paid != 0) {
            causeAccrued = 0;
            (bool ok,) = cause.call{value: paid}("");
            if (ok) {
                causePaidTotal += paid;
            } else {
                causeAccrued = paid;
                emit CauseSendFailed(paid);
                paid = 0;
            }
        }

        // A week with no pot still restarts the stream when reward is waiting in the locker from a time nobody
        // was locked.
        uint256 pot = potAccrued;
        if (pot != 0 || locker.unassignedNow() != 0) {
            potAccrued = 0;
            potFundedTotal += pot;
            locker.notifyReward{value: pot}();
        }
        _receipts.push(
            Receipt({
                week: uint64(week),
                timestamp: uint64(block.timestamp),
                blockNumber: _l2Block(),
                causePaid: uint128(paid),
                potFunded: uint128(pot)
            })
        );
        emit WeeklyRun(week, paid, pot);
    }

    function receiptCount() external view returns (uint256) {
        return _receipts.length;
    }

    function receipt(uint256 i) external view returns (Receipt memory) {
        return _receipts[i];
    }

    /// @dev `block.number` on an Arbitrum chain is the L1 block; ArbSys (0x64) gives the L2 block. Elsewhere (a local
    /// chain without the precompile) the call returns nothing and `block.number` is used.
    function _l2Block() private view returns (uint64) {
        (bool ok, bytes memory ret) = address(100).staticcall(abi.encodeWithSignature("arbBlockNumber()"));
        if (ok && ret.length == 32) return uint64(abi.decode(ret, (uint256)));
        return uint64(block.number);
    }
}
