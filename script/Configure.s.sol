// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// Configure script (Lasna): setVault + optional coverDebt top-up.
// Not yet executed — see deploy-runbook.md.
// Env: RC_ADDRESS, VAULT_ADDRESS, COVER_DEBT_WEI (default 0).

import {Script, console} from "forge-std/Script.sol";
import {LegacySwitchRC} from "../src/LegacySwitchRC.sol";

contract Configure is Script {
    function run() external {
        LegacySwitchRC rc = LegacySwitchRC(payable(vm.envAddress("RC_ADDRESS")));
        address vault = vm.envAddress("VAULT_ADDRESS");
        uint256 cover = vm.envOr("COVER_DEBT_WEI", uint256(0));

        vm.startBroadcast();
        rc.setVault(vault);
        if (cover > 0) rc.coverDebt{value: cover}();
        vm.stopBroadcast();

        console.log("Configured RC vault:", vault);
    }
}
