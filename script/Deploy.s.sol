// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {NexwardVault} from "../src/NexwardVault.sol";
import {IPonsFactory} from "../src/interfaces/IPons.sol";

/// @notice Deploys the vault: the address the coin's creator fees are pointed at when it is launched on Pons.
/// Env: PRIVATE_KEY (deployer, also the launcher who binds the coin later), CAUSE (the cause recipient),
/// PONS_FACTORY (defaults to the Pons launch factory on 4663). On chain 4663 it refuses to run unless
/// CONFIRM=CONFIRM, the cause is the EFF address and the factory is the Pons one.
contract Deploy is Script {
    address internal constant PONS_FACTORY = 0x134216dE473810945cD63d6c874e7a5c42E64ced;
    address internal constant EFF = 0x1ca9EB2a5C213d417269134b80111F57e1644105;

    function run() external returns (NexwardVault vault) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address pons = vm.envOr("PONS_FACTORY", PONS_FACTORY);
        address cause = vm.envAddress("CAUSE");

        if (block.chainid == 4663) {
            require(keccak256(bytes(vm.envOr("CONFIRM", string("")))) == keccak256("CONFIRM"), "mainnet needs CONFIRM");
            require(cause == EFF, "mainnet cause must be the EFF address");
            require(pons == PONS_FACTORY, "mainnet factory must be the Pons launch factory");
        }
        require(pons.code.length > 0, "no factory at PONS_FACTORY");

        address predicted = vm.computeCreateAddress(deployer, vm.getNonce(deployer));
        console2.log("deployer", deployer);
        console2.log("vault (predicted)", predicted);

        vm.startBroadcast(pk);
        vault = new NexwardVault(IPonsFactory(pons), cause, deployer);
        vm.stopBroadcast();

        require(address(vault) == predicted, "vault address moved; rerun");
        console2.log("vault", address(vault));
        console2.log("cause", vault.cause());
        console2.log("epoch0", vault.epoch0());
    }
}
