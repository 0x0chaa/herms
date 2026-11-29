// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsToken} from "../src/HermsToken.sol";
import {HermsUnlocker} from "../src/HermsUnlocker.sol";

/// Deploys HermsUnlocker with the website's ladder and hands the vault over to it.
/// Also closes eNVDA (it unlocks at $7K) and closes eNVDA on the old v1 vault.
/// Signed by the current vault owner (DEPLOYER_KEY). env: VAULT, OLD_VAULT, KEEPER
contract Handover is Script {
    function run() external {
        HermsVault vault = HermsVault(payable(vm.envAddress("VAULT")));
        address oldVault = vm.envAddress("OLD_VAULT");
        address keeper = vm.envAddress("KEEPER");

        string[15] memory syms = ["NVDA", "XYZ100", "SP500", "SNDK", "GOOGL", "MU", "AMZN", "MSFT", "AMD", "COIN", "HOOD", "PLTR", "TSLA", "AAPL", "META"];
        uint256[15] memory tg = [uint256(7_000), 15_000, 30_000, 50_000, 85_000, 120_000, 150_000, 250_000, 400_000, 600_000, 800_000, 1_000_000, 1_500_000, 2_500_000, 4_000_000];
        string[15] memory nm = ["Herms NVIDIA", "Herms Tech 100", "Herms S&P 500", "Herms Sandisk", "Herms Alphabet", "Herms Micron", "Herms Amazon", "Herms Microsoft", "Herms AMD", "Herms Coinbase", "Herms Robinhood", "Herms Palantir", "Herms Tesla", "Herms Apple", "Herms Meta"];
        bytes32[] memory ids = new bytes32[](15);
        uint256[] memory targets = new uint256[](15);
        string[] memory names = new string[](15);
        for (uint256 i; i < 15; i++) {
            ids[i] = bytes32(bytes(syms[i]));
            targets[i] = tg[i];
            names[i] = nm[i];
        }

        vm.startBroadcast();
        address admin = msg.sender;
        // markets wait for their milestone
        for (uint256 i; i < 15; i++) {
            (HermsToken token, bool open,) = vault.markets(ids[i]);
            if (address(token) != address(0) && open) vault.setMarketOpen(ids[i], false);
        }
        (HermsToken oldTok, bool oldOpen,) = HermsVault(payable(oldVault)).markets(ids[0]);
        if (address(oldTok) != address(0) && oldOpen) HermsVault(payable(oldVault)).setMarketOpen(ids[0], false);

        HermsUnlocker un = new HermsUnlocker(address(vault), keeper, admin, ids, targets, names);
        vault.transferOwnership(address(un));
        un.acceptVault();
        vm.stopBroadcast();

        require(vault.owner() == address(un), "handover failed");
        console2.log("HermsUnlocker", address(un));
        console2.log("admin", admin);
    }
}
