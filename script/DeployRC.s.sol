// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// DRAFT deploy script (Lasna). NOT executed — see deploy-runbook.md.
// Env: BENEFICIARY, WINDOW_SECONDS (demo 180), DEMO_MODE (true/false),
//      RC_INITIAL_FUND_WEI (lREACT wei sent with deploy, e.g. 1 ether).

import {Script, console} from "forge-std/Script.sol";
import {LegacySwitchRC} from "../src/LegacySwitchRC.sol";

contract DeployRC is Script {
    function run() external returns (LegacySwitchRC rc) {
        address beneficiary = vm.envAddress("BENEFICIARY");
        uint256 windowSeconds = vm.envOr("WINDOW_SECONDS", uint256(180));
        bool demoMode = vm.envOr("DEMO_MODE", true);
        uint256 fund = vm.envOr("RC_INITIAL_FUND_WEI", uint256(0));

        vm.startBroadcast();
        rc = new LegacySwitchRC{value: fund}(beneficiary, windowSeconds, demoMode);
        vm.stopBroadcast();

        console.log("LegacySwitchRC:", address(rc));
    }
}
