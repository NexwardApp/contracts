// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IPonsFactory} from "../../src/interfaces/IPons.sol";

/// @dev A plain coin standing in for one launched on Pons: fixed supply, minted to the deployer.
contract MockCoin is ERC20 {
    constructor() ERC20("Nexward", "NEXWARD") {
        _mint(msg.sender, 1_000_000_000e18);
    }
}

/// @dev The Pons factory, hook and escrow in one contract, with the same read and claim surface. Tests credit the
/// escrow the way a fee sweep does, and can make it misbehave.
contract MockPons {
    uint24 public constant POOL_FEE = 0;
    int24 public constant TICK_SPACING = 200;

    struct Launch {
        bool exists;
        address pairToken;
        address recipient;
        bool buyback;
    }

    mapping(address => Launch) internal _launch;
    mapping(bytes32 => address) internal _coinOf;
    mapping(address => uint256) public balanceOf;
    uint256 public creditedTotal;

    address public escrowOverride;
    bool public claimReverts;
    bool public claimPaysNothing;

    function launch(address coin, address pairToken, address recipient, bool buyback) external {
        _launch[coin] = Launch(true, pairToken, recipient, buyback);
        _coinOf[poolIdOf(coin)] = coin;
    }

    function poolIdOf(address coin) public view returns (bytes32) {
        return keccak256(abi.encode(address(0), coin, POOL_FEE, TICK_SPACING, address(this)));
    }

    function setRecipient(address coin, address recipient) external {
        _launch[coin].recipient = recipient;
    }

    function setEscrow(address escrow) external {
        escrowOverride = escrow;
    }

    function setClaimReverts(bool on) external {
        claimReverts = on;
    }

    function setClaimPaysNothing(bool on) external {
        claimPaysNothing = on;
    }

    // ------------------------------------------------------------------ factory

    function getLaunchedToken(address coin) external view returns (IPonsFactory.LaunchedToken memory l) {
        Launch memory s = _launch[coin];
        if (!s.exists) return l;
        l.token = coin;
        l.deployer = s.recipient;
        l.creatorFeeRecipient = s.recipient;
        l.pairToken = s.pairToken;
        l.poolFee = POOL_FEE;
        l.tickSpacing = TICK_SPACING;
        l.buybackEnabled = s.buyback;
        l.phase = 2;
        l.exists = true;
    }

    function hookOf(address coin) external view returns (address) {
        return _launch[coin].exists ? address(this) : address(0);
    }

    // ------------------------------------------------------------------ hook

    function launches(bytes32 poolId)
        external
        view
        returns (bool, bool, address, address, address, address, uint16, uint16, uint16, uint16, uint16, bool, uint64)
    {
        address coin = _coinOf[poolId];
        Launch memory s = _launch[coin];
        return (s.exists, false, coin, s.pairToken, s.recipient, s.recipient, 0, 3000, 5000, 100, 300, s.buyback, 157_680_000);
    }

    function feeEscrow() external view returns (address) {
        return escrowOverride == address(0) ? address(this) : escrowOverride;
    }

    // ------------------------------------------------------------------ escrow

    /// @dev What a fee sweep does: credits the recipient.
    function credit(address recipient) external payable {
        balanceOf[recipient] += msg.value;
        creditedTotal += msg.value;
    }

    function claim() external {
        require(!claimReverts, "claim off");
        if (claimPaysNothing) return;
        uint256 amount = balanceOf[msg.sender];
        balanceOf[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "TransferFailed");
    }
}

interface IVaultCalls {
    function collect() external;
    function weekly() external;
    function topUp() external payable;
}

/// @dev An escrow that tries to enter the vault again while it pays out.
contract ReenteringEscrow {
    uint256 public attempts;
    uint256 public entered;

    function balanceOf(address) external view returns (uint256) {
        return address(this).balance;
    }

    function claim() external {
        IVaultCalls v = IVaultCalls(msg.sender);
        attempts += 3;
        try v.collect() {
            entered++;
        } catch {}
        try v.weekly() {
            entered++;
        } catch {}
        try v.topUp{value: 1}() {
            entered++;
        } catch {}
        (bool ok,) = msg.sender.call{value: address(this).balance}("");
        require(ok, "pay");
    }

    receive() external payable {}
}

/// @dev An escrow that says it owes something and then burns every bit of gas it is given.
contract GasBurningEscrow {
    function balanceOf(address) external pure returns (uint256) {
        return 1 ether;
    }

    function claim() external pure {
        while (true) {}
    }
}

/// @dev An escrow that burns every bit of gas it is given as soon as it is asked what it owes.
contract GasBurningReadEscrow {
    function balanceOf(address) external pure returns (uint256) {
        while (true) {}
        return 0;
    }

    function claim() external {}
}

/// @dev An escrow whose answers are not one word long.
contract MalformedEscrow {
    function balanceOf(address) external pure returns (uint256, uint256) {
        return (1 ether, 1 ether);
    }

    function claim() external {}
}
