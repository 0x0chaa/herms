// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsUnlocker} from "../src/HermsUnlocker.sol";

/// Fresh deployment on any chain: vault + six launch markets (closed) + unlocker that owns the vault.
/// The signer (DEPLOYER_KEY) becomes the unlocker admin.
/// env: KEEPER, TREASURY, HL_ACCOUNT, STABLE (the chain's 6-decimal dollar token), NAME_PREFIX (e.g. "Herms")
contract DeployAll is Script {
    string[15] internal SYMS =
        ["NVDA", "XYZ100", "SP500", "SNDK", "GOOGL", "MU", "AMZN", "MSFT", "AMD", "COIN", "HOOD", "PLTR", "TSLA", "AAPL", "META"];
    uint256[15] internal TARGETS = [
        uint256(10_000), 20_000, 35_000, 50_000, 85_000, 120_000, 150_000, 250_000, 400_000, 600_000, 800_000,
        1_000_000, 1_500_000, 2_500_000, 4_000_000
    ];
    string[15] internal LABELS = [
        "NVIDIA", "Tech 100", "S&P 500", "Sandisk", "Alphabet", "Micron", "Amazon", "Microsoft", "AMD", "Coinbase",
        "Robinhood", "Palantir", "Tesla", "Apple", "Meta"
    ];

    function run() external {
        address keeper = vm.envAddress("KEEPER");
        address treasury = vm.envAddress("TREASURY");
        address hl = vm.envAddress("HL_ACCOUNT");
        address stable = vm.envAddress("STABLE");
        string memory prefix = vm.envOr("NAME_PREFIX", string("Herms"));

        bytes32[] memory ids = new bytes32[](15);
        uint256[] memory targets = new uint256[](15);
        string[] memory names = new string[](15);
        for (uint256 i; i < 15; i++) {
            ids[i] = bytes32(bytes(SYMS[i]));
            targets[i] = TARGETS[i];
            names[i] = string.concat(prefix, " ", LABELS[i]);
        }

        vm.startBroadcast();
        (, address admin,) = vm.readCallers();
        HermsVault vault = new HermsVault(keeper, treasury, hl, stable);
        for (uint256 i; i < 6; i++) {
            address t = vault.addMarket(ids[i], names[i], string.concat("e", SYMS[i]));
            console2.log(string.concat("e", SYMS[i]), t);
        }
        HermsUnlocker un = new HermsUnlocker(address(vault), keeper, admin, ids, targets, names);
        vault.transferOwnership(address(un));
        un.acceptVault();
        vm.stopBroadcast();

        require(vault.owner() == address(un), "handover failed");
        console2.log("NEW_VAULT", address(vault));
        console2.log("NEW_UNLOCKER", address(un));
        console2.log("ADMIN", admin);
    }
}
