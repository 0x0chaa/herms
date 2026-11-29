// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsToken} from "../src/HermsToken.sol";
import {HermsUnlocker} from "../src/HermsUnlocker.sol";
import {MockUSDC} from "./HermsVault.t.sol";

contract HermsUnlockerTest is Test {
    HermsVault vault;
    HermsUnlocker un;
    address keeper = makeAddr("keeper");
    address admin = makeAddr("admin");
    bytes32 constant NVDA = "NVDA";
    bytes32 constant AMZN = "AMZN";

    function setUp() public {
        MockUSDC usdc = new MockUSDC();
        vault = new HermsVault(keeper, makeAddr("treasury"), makeAddr("hl"), address(usdc));
        vault.addMarket(NVDA, "Herms NVIDIA", "eNVDA");
        bytes32[] memory ids = new bytes32[](2);
        uint256[] memory t = new uint256[](2);
        string[] memory n = new string[](2);
        (ids[0], t[0], n[0]) = (NVDA, 7_000, "Herms NVIDIA");
        (ids[1], t[1], n[1]) = (AMZN, 150_000, "Herms Amazon");
        un = new HermsUnlocker(address(vault), keeper, admin, ids, t, n);
        vault.transferOwnership(address(un));
        un.acceptVault();
    }

    function _open(bytes32 id) internal view returns (bool o) {
        (, o,) = vault.markets(id);
    }

    function test_handover() public view {
        assertEq(vault.owner(), address(un));
    }

    function test_unlockOpensExistingMarket() public {
        vm.prank(keeper);
        un.unlock(NVDA, 7_200);
        assertTrue(_open(NVDA));
        (,, bool done) = un.milestones(NVDA);
        assertTrue(done);
    }

    function test_unlockCreatesMissingMarket() public {
        vm.prank(keeper);
        un.unlock(AMZN, 151_000);
        (HermsToken token, bool open,) = vault.markets(AMZN);
        assertTrue(open);
        assertEq(HermsToken(token).symbol(), "eAMZN");
        assertEq(HermsToken(token).name(), "Herms Amazon");
    }

    function test_belowTargetReverts() public {
        vm.prank(keeper);
        vm.expectRevert(HermsUnlocker.BelowTarget.selector);
        un.unlock(NVDA, 6_999);
    }

    function test_onlyKeeper() public {
        vm.expectRevert(HermsUnlocker.NotKeeper.selector);
        un.unlock(NVDA, 10_000);
    }

    function test_onceOnly() public {
        vm.startPrank(keeper);
        un.unlock(NVDA, 8_000);
        vm.expectRevert(HermsUnlocker.AlreadyUnlocked.selector);
        un.unlock(NVDA, 8_000);
        vm.stopPrank();
    }

    function test_unknownMilestone() public {
        vm.prank(keeper);
        vm.expectRevert(HermsUnlocker.UnknownMilestone.selector);
        un.unlock("TSLA", 9e9);
    }

    function test_due() public view {
        bytes32[] memory d = un.due(200_000);
        assertEq(d.length, 2);
        assertEq(un.due(10_000).length, 1);
        assertEq(un.due(1_000).length, 0);
    }

    function test_adminEmergencyPause() public {
        vm.prank(admin);
        un.execute(address(vault), abi.encodeCall(HermsVault.setPaused, (true)));
        assertTrue(vault.paused());
    }

    function test_adminCanTakeVaultBack() public {
        vm.prank(admin);
        un.execute(address(vault), abi.encodeCall(HermsVault.transferOwnership, (admin)));
        vm.prank(admin);
        vault.acceptOwnership();
        assertEq(vault.owner(), admin);
    }

    function test_strangerCannotExecute() public {
        vm.expectRevert(HermsUnlocker.NotAdmin.selector);
        un.execute(address(vault), abi.encodeCall(HermsVault.setPaused, (true)));
    }

    function test_strangerCannotCallVault() public {
        vm.expectRevert(HermsVault.NotOwner.selector);
        vault.setMarketOpen(NVDA, true);
    }
}
