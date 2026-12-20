// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {NexwardVault} from "../src/NexwardVault.sol";

/// @notice Names the coin of a deployed vault and creates its locker. Env: PRIVATE_KEY (the launcher), VAULT, COIN.
/// The vault itself refuses a coin that was not launched on Pons against Ethereum, whose creator fees are not paid
/// to the vault, or whose buyback is on. On chain 4663 the script refuses to run unless CONFIRM=CONFIRM.
contract Bind is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        NexwardVault vault = NexwardVault(payable(vm.envAddress("VAULT")));
        address coin = vm.envAddress("COIN");

        if (block.chainid == 4663) {
            require(keccak256(bytes(vm.envOr("CONFIRM", string("")))) == keccak256("CONFIRM"), "mainnet needs CONFIRM");
        }
        require(address(vault).code.length > 0, "no vault at VAULT");
        require(coin.code.length > 0, "no coin at COIN");
        require(vault.launcher() == vm.addr(pk), "this key is not the launcher");
        require(!vault.bound(), "already bound");
        console2.log("launcher", vm.addr(pk));
        console2.log("vault", address(vault));
        console2.log("coin", coin);
        console2.log("coin name", IERC20Metadata(coin).name());
        console2.log("coin symbol", IERC20Metadata(coin).symbol());

        vm.startBroadcast(pk);
        vault.bind(coin);
        vm.stopBroadcast();

        console2.log("locker", address(vault.locker()));
        console2.log("fee recipient", vault.feeRecipient());
    }
}
