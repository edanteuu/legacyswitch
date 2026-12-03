// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// DRAFT deploy script (Base Sepolia). NOT executed — see deploy-runbook.md.
// Env: RC_ADDRESS, BENEFICIARY, OWNER (defaults to broadcaster).

import {Script, console} from "forge-std/Script.sol";
import {LegacyVault} from "../src/LegacyVault.sol";

contract DeployVault is Script {
    address internal constant BASE_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;

    function run() external returns (LegacyVault vault) {
        address rcAddress = vm.envAddress("RC_ADDRESS");
        address beneficiary = vm.envAddress("BENEFICIARY");
        address owner = vm.envOr("OWNER", msg.sender);

        vm.startBroadcast();
        vault = new LegacyVault(BASE_PROXY, rcAddress, owner, beneficiary);
        vm.stopBroadcast();

        console.log("LegacyVault:", address(vault));
    }
}
