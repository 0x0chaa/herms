// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsToken} from "../src/HermsToken.sol";
import {HermsUnlocker} from "../src/HermsUnlocker.sol";
import {MockUSDC} from "./HermsVault.t.sol";
import {Redeploy} from "../script/Redeploy.s.sol";

contract RedeployTest is Test {
    // forge's default broadcaster when no key is given
    address constant SENDER = 0x1804c8AB1F12E6bbf3894d4083f33e07309d1f38;
    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    HermsVault oldVault;
    HermsUnlocker oldUn;
    MockUSDC usdc;

    function setUp() public {
        usdc = new MockUSDC();
        oldVault = new HermsVault(keeper, treasury, makeAddr("hl"), address(usdc));
        oldVault.addMarket("NVDA", "Herms NVIDIA", "eNVDA");
        bytes32[] memory ids = new bytes32[](1);
        uint256[] memory t = new uint256[](1);
        string[] memory n = new string[](1);
        (ids[0], t[0], n[0]) = (bytes32("NVDA"), 7_000, "Herms NVIDIA");
        oldUn = new HermsUnlocker(address(oldVault), keeper, SENDER, ids, t, n);
        oldVault.transferOwnership(address(oldUn));
        oldUn.acceptVault();

        vm.setEnv("KEEPER", vm.toString(keeper));
        vm.setEnv("TREASURY", vm.toString(treasury));
        vm.setEnv("HL_ACCOUNT", vm.toString(makeAddr("hl")));
        vm.setEnv("USDC", vm.toString(address(usdc)));
        vm.setEnv("OLD_VAULT", vm.toString(address(oldVault)));
        vm.setEnv("OLD_UNLOCKER", vm.toString(address(oldUn)));
    }

    function test_redeploy() public {
        vm.recordLogs();
        new Redeploy().run();
        assertTrue(oldVault.paused());

        // the new vault is the first contract other than the old vault that emitted MarketAdded
        Vm.Log[] memory logs = vm.getRecordedLogs();
        address newVault;
        bytes32 sig = keccak256("MarketAdded(bytes32,address)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig && logs[i].emitter != address(oldVault)) {
                newVault = logs[i].emitter;
                break;
            }
        }
        assertTrue(newVault != address(0));
        HermsVault v = HermsVault(payable(newVault));
        assertEq(HermsToken(v.tokenOf("NVDA")).name(), "Zapstocks NVIDIA");
        assertEq(HermsToken(v.tokenOf("NVDA")).symbol(), "eNVDA");
        assertEq(HermsToken(v.tokenOf("SNDK")).name(), "Zapstocks Sandisk");
        (, bool open,) = v.markets("NVDA");
        assertFalse(open);
        HermsUnlocker un = HermsUnlocker(v.owner());
        assertEq(un.admin(), SENDER);
        assertEq(un.keeper(), keeper);
        assertEq(un.milestoneCount(), 15);
        (uint256 tgt, string memory nm,) = un.milestones("AMZN");
        assertEq(tgt, 150_000);
        assertEq(nm, "Zapstocks Amazon");

        // unlocking a later milestone creates its token with the new name
        vm.prank(keeper);
        un.unlock("AMZN", 200_000);
        assertEq(HermsToken(v.tokenOf("AMZN")).name(), "Zapstocks Amazon");
    }

    function test_refusesWhenOldTokensOut() public {
        // a holder still has old eNVDA
        HermsToken tok = HermsToken(oldVault.tokenOf("NVDA"));
        vm.prank(address(oldVault));
        tok.mint(address(this), 1);
        Redeploy r = new Redeploy();
        vm.expectRevert();
        r.run();
    }
}

