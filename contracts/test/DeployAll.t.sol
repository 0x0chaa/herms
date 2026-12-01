// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsToken} from "../src/HermsToken.sol";
import {HermsUnlocker} from "../src/HermsUnlocker.sol";
import {MockUSDC} from "./HermsVault.t.sol";
import {DeployAll} from "../script/DeployAll.s.sol";

contract DeployAllTest is Test {
    function test_deployAll() public {
        MockUSDC usdc = new MockUSDC();
        address keeper = makeAddr("keeper");
        vm.setEnv("KEEPER", vm.toString(keeper));
        vm.setEnv("TREASURY", vm.toString(makeAddr("treasury")));
        vm.setEnv("HL_ACCOUNT", vm.toString(makeAddr("hl")));
        vm.setEnv("STABLE", vm.toString(address(usdc)));
        vm.setEnv("NAME_PREFIX", "Herms");
        vm.recordLogs();
        new DeployAll().run();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("MarketAdded(bytes32,address)");
        address v;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) { v = logs[i].emitter; break; }
        }
        HermsVault vault = HermsVault(payable(v));
        assertEq(HermsToken(vault.tokenOf("NVDA")).name(), "Herms NVIDIA");
        assertEq(HermsToken(vault.tokenOf("NVDA")).symbol(), "eNVDA");
        HermsUnlocker un = HermsUnlocker(vault.owner());
        assertEq(un.keeper(), keeper);
        assertEq(un.milestoneCount(), 15);
        (, string memory nm,) = un.milestones("META");
        assertEq(nm, "Herms Meta");
        vm.prank(keeper);
        un.unlock("NVDA", 10_000);
        (, bool open,) = vault.markets("NVDA");
        assertTrue(open);
    }
}
