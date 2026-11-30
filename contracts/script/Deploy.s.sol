// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {HermsVault} from "../src/HermsVault.sol";

/// Deploys the vault and the six launch markets. Markets start closed; open them with setMarketOpen
/// once the keeper is running.
///
/// env: KEEPER, TREASURY, HL_ACCOUNT, USDC
/// forge script script/Deploy.s.sol --rpc-url $ELYSIUM_RPC --private-key $DEPLOYER_KEY --broadcast
contract Deploy is Script {
    function run() external {
        address keeper = vm.envAddress("KEEPER");
        address treasury = vm.envAddress("TREASURY");
        address hl = vm.envAddress("HL_ACCOUNT");
        address usdc = vm.envAddress("USDC");

        vm.startBroadcast();
        HermsVault vault = new HermsVault(keeper, treasury, hl, usdc);
        _add(vault, "NVDA", "Zapstocks NVIDIA", "eNVDA");
        _add(vault, "GOOGL", "Zapstocks Alphabet", "eGOOGL");
        _add(vault, "SP500", "Zapstocks S&P 500", "eSP500");
        _add(vault, "XYZ100", "Zapstocks Tech 100", "eXYZ100");
        _add(vault, "MU", "Zapstocks Micron", "eMU");
        _add(vault, "SNDK", "Zapstocks Sandisk", "eSNDK");
        vm.stopBroadcast();

        console2.log("HermsVault", address(vault));
    }

    function _add(HermsVault v, bytes32 id, string memory n, string memory s) internal {
        address t = v.addMarket(id, n, s);
        console2.log(s, t);
    }
}
