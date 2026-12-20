// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {INexwardLocker} from "./interfaces/INexwardLocker.sol";

/// @title NexwardLocker
/// @notice The weekly pot. Holders lock NEXWARD; every weekly run of the vault streams that week's Ethereum to the
/// lockers over seven days, pro rata to the amount locked. Unlocking takes seven days and earns nothing meanwhile.
/// Reward time that passes while nothing is locked is kept and streamed again with the next week. No owner.
/// @dev StakingRewards shape with a scaled rate. Rounding is always down, so the contract can always pay what it owes.
contract NexwardLocker is INexwardLocker {
    using SafeERC20 for IERC20;

    uint256 public constant DURATION = 7 days;
    uint256 public constant UNLOCK_DELAY = 7 days;
    /// @dev 1e36: rounding loses under totalLocked / 1e36 + 1 wei per update. A scale of 1e18 would lose up to
    /// totalLocked / 1e18 wei per update, which adds up to about 4e13 wei over a long run.
    uint256 private constant SCALE = 1e36;

    IERC20 public immutable token;
    address public immutable vault;

    uint256 public totalLocked;
    /// @notice Reward rate in wei per second, times 1e36.
    uint256 public rateScaled;
    uint256 public periodFinish;
    uint256 public lastUpdate;
    /// @notice Reward per locked token-wei, times 1e36.
    uint256 public rewardPerTokenStored;
    /// @notice Reward that streamed while nothing was locked; added to the next stream.
    uint256 public unassigned;

    uint256 public rewardsFunded;
    uint256 public rewardsPaid;

    mapping(address => uint256) public locked;
    mapping(address => uint256) public unlocking;
    mapping(address => uint256) public unlockAt;
    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    bool private transient _entered;

    event Locked(address indexed user, uint256 amount);
    event UnlockRequested(address indexed user, uint256 amount, uint256 unlockAt);
    event UnlockCancelled(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 amount);
    event RewardAdded(uint256 amount, uint256 periodFinish);

    error OnlyVault();
    error ZeroAmount();
    error TooMuch();
    error StillLocked();
    error NothingUnlocking();
    error Reentrancy();
    error EthSendFailed();

    constructor(IERC20 token_, address vault_) {
        token = token_;
        vault = vault_;
    }

    modifier nonReentrant() {
        if (_entered) revert Reentrancy();
        _entered = true;
        _;
        _entered = false;
    }

    // ------------------------------------------------------------------ views

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 t = lastTimeRewardApplicable();
        if (t <= lastUpdate || totalLocked == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + (rateScaled * (t - lastUpdate)) / totalLocked;
    }

    function earned(address user) public view returns (uint256) {
        return rewards[user] + (locked[user] * (rewardPerToken() - userRewardPerTokenPaid[user])) / SCALE;
    }

    /// @notice Ethereum still to stream in the current period.
    function remainingStream() public view returns (uint256) {
        uint256 t = lastTimeRewardApplicable();
        return periodFinish > t ? (rateScaled * (periodFinish - t)) / SCALE : 0;
    }

    /// @notice Unassigned reward including the stream that has run since the last update while nothing was locked.
    function unassignedNow() public view returns (uint256) {
        uint256 t = lastTimeRewardApplicable();
        if (totalLocked != 0 || t <= lastUpdate) return unassigned;
        return unassigned + (rateScaled * (t - lastUpdate)) / SCALE;
    }

    /// @notice Current stream in wei per second (rounded down).
    function rewardRate() external view returns (uint256) {
        return block.timestamp < periodFinish ? rateScaled / SCALE : 0;
    }

    // ------------------------------------------------------------------ accounting

    function _updateGlobal() private {
        uint256 t = lastTimeRewardApplicable();
        if (t > lastUpdate) {
            if (totalLocked == 0) {
                unassigned += (rateScaled * (t - lastUpdate)) / SCALE;
            } else {
                rewardPerTokenStored += (rateScaled * (t - lastUpdate)) / totalLocked;
            }
            lastUpdate = t;
        }
    }

    function _update(address user) private {
        _updateGlobal();
        rewards[user] = earned(user);
        userRewardPerTokenPaid[user] = rewardPerTokenStored;
    }

    // ------------------------------------------------------------------ user actions

    function lock(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _update(msg.sender);
        token.safeTransferFrom(msg.sender, address(this), amount);
        locked[msg.sender] += amount;
        totalLocked += amount;
        emit Locked(msg.sender, amount);
    }

    /// @notice Moves `amount` from locked to unlocking. Coins whose seven days are already over are sent to the
    /// caller first; everything still unlocking, with the new amount, becomes free seven days from now.
    function requestUnlock(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (amount > locked[msg.sender]) revert TooMuch();
        _update(msg.sender);
        uint256 ready = unlocking[msg.sender];
        if (ready != 0 && block.timestamp >= unlockAt[msg.sender]) {
            unlocking[msg.sender] = 0;
            token.safeTransfer(msg.sender, ready);
            emit Withdrawn(msg.sender, ready);
        }
        locked[msg.sender] -= amount;
        totalLocked -= amount;
        unlocking[msg.sender] += amount;
        uint256 at = block.timestamp + UNLOCK_DELAY;
        unlockAt[msg.sender] = at;
        emit UnlockRequested(msg.sender, amount, at);
    }

    /// @notice Puts the whole unlocking amount back to locked.
    function cancelUnlock() external nonReentrant {
        uint256 amount = unlocking[msg.sender];
        if (amount == 0) revert NothingUnlocking();
        _update(msg.sender);
        unlocking[msg.sender] = 0;
        unlockAt[msg.sender] = 0;
        locked[msg.sender] += amount;
        totalLocked += amount;
        emit UnlockCancelled(msg.sender, amount);
    }

    function withdraw() external nonReentrant {
        uint256 amount = unlocking[msg.sender];
        if (amount == 0) revert NothingUnlocking();
        if (block.timestamp < unlockAt[msg.sender]) revert StillLocked();
        unlocking[msg.sender] = 0;
        unlockAt[msg.sender] = 0;
        token.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function claim() external nonReentrant returns (uint256 paid) {
        _update(msg.sender);
        paid = rewards[msg.sender];
        if (paid == 0) return 0;
        rewards[msg.sender] = 0;
        rewardsPaid += paid;
        (bool ok,) = msg.sender.call{value: paid}("");
        if (!ok) revert EthSendFailed();
        emit RewardPaid(msg.sender, paid);
    }

    // ------------------------------------------------------------------ vault

    /// @inheritdoc INexwardLocker
    /// @dev Only the vault, at most once per week by the vault's own rule. Starts a new seven-day stream of the value
    /// sent plus what is left of the current stream plus anything unassigned.
    function notifyReward() external payable {
        if (msg.sender != vault) revert OnlyVault();
        _updateGlobal();
        uint256 amountScaled = (msg.value + unassigned) * SCALE;
        unassigned = 0;
        rewardsFunded += msg.value;
        if (block.timestamp < periodFinish) {
            amountScaled += rateScaled * (periodFinish - block.timestamp);
        }
        rateScaled = amountScaled / DURATION;
        lastUpdate = block.timestamp;
        periodFinish = block.timestamp + DURATION;
        emit RewardAdded(msg.value, periodFinish);
    }
}
