// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsUnlocker} from "../src/HermsUnlocker.sol";

/// Zapstocks rebrand: a fresh vault whose tokens are named "Zapstocks …", plus a fresh unlocker that owns it.
/// The old vault (empty: no tokens out) is paused and its fees go to the treasury.
///
/// Signed by the unlocker admin (DEPLOYER_KEY), who becomes admin of the new unlocker too.
/// env: KEEPER, TREASURY, HL_ACCOUNT, USDC, OLD_VAULT, OLD_UNLOCKER
contract Redeploy is Script {
    string[15] internal SYMS =
        ["NVDA", "XYZ100", "SP500", "SNDK", "GOOGL", "MU", "AMZN", "MSFT", "AMD", "COIN", "HOOD", "PLTR", "TSLA", "AAPL", "META"];
    uint256[15] internal TARGETS = [
        uint256(7_000), 15_000, 30_000, 50_000, 85_000, 120_000, 150_000, 250_000, 400_000, 600_000, 800_000,
        1_000_000, 1_500_000, 2_500_000, 4_000_000
    ];
    string[15] internal NAMES = [
        "Zapstocks NVIDIA", "Zapstocks Tech 100", "Zapstocks S&P 500", "Zapstocks Sandisk", "Zapstocks Alphabet",
        "Zapstocks Micron", "Zapstocks Amazon", "Zapstocks Microsoft", "Zapstocks AMD", "Zapstocks Coinbase",
        "Zapstocks Robinhood", "Zapstocks Palantir", "Zapstocks Tesla", "Zapstocks Apple", "Zapstocks Meta"
    ];

    function run() external {
        address keeper = vm.envAddress("KEEPER");
        address treasury = vm.envAddress("TREASURY");
        address hl = vm.envAddress("HL_ACCOUNT");
        address usdc = vm.envAddress("USDC");
        HermsVault oldVault = HermsVault(payable(vm.envAddress("OLD_VAULT")));
        HermsUnlocker oldUn = HermsUnlocker(vm.envAddress("OLD_UNLOCKER"));

        // Safety: nobody may hold an old token.
        for (uint256 i; i < 6; i++) {
            bytes32 id = bytes32(bytes(SYMS[i]));
            if (oldVault.tokenOf(id) == address(0)) continue;
            (uint256 supply,,) = oldVault.reserves(id);
            require(supply == 0, string.concat("old vault still has e", SYMS[i], " supply"));
        }

        bytes32[] memory ids = new bytes32[](15);
        uint256[] memory targets = new uint256[](15);
        string[] memory names = new string[](15);
        for (uint256 i; i < 15; i++) {
            ids[i] = bytes32(bytes(SYMS[i]));
            targets[i] = TARGETS[i];
            names[i] = NAMES[i];
        }

        vm.startBroadcast();
        (, address admin,) = vm.readCallers();
        require(oldUn.admin() == admin, "signer is not the old unlocker admin");

        // retire the old vault
        oldUn.execute(address(oldVault), abi.encodeCall(HermsVault.setPaused, (true)));
        oldUn.execute(address(oldVault), abi.encodeCall(HermsVault.withdrawFees, (treasury)));

        // new vault with the six launch markets (closed until their milestone)
        HermsVault vault = new HermsVault(keeper, treasury, hl, usdc);
        for (uint256 i; i < 6; i++) {
            address t = vault.addMarket(ids[i], names[i], string.concat("e", SYMS[i]));
            console2.log(string.concat("e", SYMS[i]), t);
        }

        // new unlocker owns it
        HermsUnlocker un = new HermsUnlocker(address(vault), keeper, admin, ids, targets, names);
        vault.transferOwnership(address(un));
        un.acceptVault();
        vm.stopBroadcast();

        require(vault.owner() == address(un), "handover failed");
        require(oldVault.paused(), "old vault not paused");
        console2.log("NEW_VAULT", address(vault));
        console2.log("NEW_UNLOCKER", address(un));
        console2.log("ADMIN", admin);
    }
}
