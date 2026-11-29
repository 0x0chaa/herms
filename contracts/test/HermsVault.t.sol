// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsToken} from "../src/HermsToken.sol";

contract HermsVaultTest is Test {
    HermsVault vault;
    HermsToken nvda;
    bytes32 constant NVDA = "NVDA";

    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address hl = makeAddr("hl");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vault = new HermsVault(keeper, treasury, hl);
        nvda = HermsToken(vault.addMarket(NVDA, "Herms NVIDIA", "eNVDA"));
        vault.setMarketOpen(NVDA, true);
        vm.deal(alice, 100 ether);
        vm.deal(keeper, 100 ether);
    }

    function _mint(uint256 hypeIn, uint256 tokensOut) internal returns (uint256 id) {
        vm.prank(alice);
        id = vault.requestMint{value: hypeIn}(NVDA, tokensOut);
        vm.prank(keeper);
        vault.fulfillMint(id, tokensOut);
    }

    // ---------------------------------------------------------------- mint
    function test_mintFlow() public {
        uint256 id = _mint(10 ether, 2 ether);
        assertEq(nvda.balanceOf(alice), 2 ether);
        assertEq(nvda.totalSupply(), 2 ether);
        assertEq(treasury.balance, 10 ether - 0.01 ether); // 0.10% fee
        assertEq(vault.feesAccrued(), 0.01 ether);
        assertEq(uint256(vault.getRequest(id).status), uint256(HermsVault.Status.Filled));
        (uint256 supply,, address acct) = vault.reserves(NVDA);
        assertEq(supply, 2 ether);
        assertEq(acct, hl);
    }

    function test_mintSlippageReverts() public {
        vm.prank(alice);
        uint256 id = vault.requestMint{value: 1 ether}(NVDA, 5 ether);
        vm.prank(keeper);
        vm.expectRevert(HermsVault.Slippage.selector);
        vault.fulfillMint(id, 4 ether);
    }

    function test_mintClosedMarketReverts() public {
        vault.setMarketOpen(NVDA, false);
        vm.prank(alice);
        vm.expectRevert(HermsVault.MarketClosed.selector);
        vault.requestMint{value: 1 ether}(NVDA, 1);
    }

    function test_onlyKeeperFulfills() public {
        vm.prank(alice);
        uint256 id = vault.requestMint{value: 1 ether}(NVDA, 1);
        vm.prank(bob);
        vm.expectRevert(HermsVault.NotKeeper.selector);
        vault.fulfillMint(id, 1);
    }

    function test_cannotFulfillTwice() public {
        uint256 id = _mint(1 ether, 1 ether);
        vm.prank(keeper);
        vm.expectRevert(HermsVault.NotPending.selector);
        vault.fulfillMint(id, 1 ether);
    }

    // ---------------------------------------------------------------- cancel
    function test_userCancelAfterDelay() public {
        vm.prank(alice);
        uint256 id = vault.requestMint{value: 3 ether}(NVDA, 1);
        vm.prank(alice);
        vm.expectRevert(HermsVault.TooEarly.selector);
        vault.cancel(id);
        vm.warp(block.timestamp + 15 minutes);
        uint256 before = alice.balance;
        vm.prank(alice);
        vault.cancel(id);
        assertEq(alice.balance, before + 3 ether);
    }

    function test_strangerCannotCancel() public {
        vm.prank(alice);
        uint256 id = vault.requestMint{value: 1 ether}(NVDA, 1);
        vm.warp(block.timestamp + 1 days);
        vm.prank(bob);
        vm.expectRevert(HermsVault.NotAllowed.selector);
        vault.cancel(id);
    }

    function test_keeperCancelRefunds() public {
        vm.prank(alice);
        uint256 id = vault.requestMint{value: 2 ether}(NVDA, 1);
        uint256 before = alice.balance;
        vm.prank(keeper);
        vault.cancel(id);
        assertEq(alice.balance, before + 2 ether);
    }

    // ---------------------------------------------------------------- redeem
    function test_redeemFlow() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 1 ether);
        uint256 id = vault.requestRedeem(NVDA, 1 ether, 4 ether);
        vm.stopPrank();
        assertEq(nvda.balanceOf(address(vault)), 1 ether);

        uint256 before = alice.balance;
        vm.prank(keeper);
        vault.fulfillRedeem{value: 5 ether}(id, 5 ether);
        assertEq(alice.balance, before + 5 ether - 0.005 ether);
        assertEq(nvda.totalSupply(), 1 ether);
        assertEq(nvda.balanceOf(address(vault)), 0);
        assertEq(vault.feesAccrued(), 0.01 ether + 0.005 ether);
    }

    function test_redeemWrongValueReverts() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 1 ether);
        uint256 id = vault.requestRedeem(NVDA, 1 ether, 1);
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(HermsVault.WrongValue.selector);
        vault.fulfillRedeem{value: 1 ether}(id, 2 ether);
    }

    function test_redeemCancelReturnsTokens() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 2 ether);
        uint256 id = vault.requestRedeem(NVDA, 2 ether, 1);
        vm.warp(block.timestamp + 15 minutes);
        vault.cancel(id);
        vm.stopPrank();
        assertEq(nvda.balanceOf(alice), 2 ether);
    }

    // ---------------------------------------------------------------- admin
    function test_feesWithdrawOnlyFees() public {
        _mint(10 ether, 1 ether);
        vm.prank(alice);
        vault.requestMint{value: 5 ether}(NVDA, 1); // pending, must stay untouched
        vault.withdrawFees(bob);
        assertEq(bob.balance, 0.01 ether);
        assertEq(address(vault).balance, 5 ether);
    }

    function test_pauseBlocksRequests() public {
        vault.setPaused(true);
        vm.prank(alice);
        vm.expectRevert(HermsVault.IsPaused.selector);
        vault.requestMint{value: 1 ether}(NVDA, 1);
    }

    function test_feeCap() public {
        vm.expectRevert(HermsVault.FeeTooHigh.selector);
        vault.setFeeBps(101);
    }

    function test_onlyVaultMintsTokens() public {
        vm.expectRevert(HermsToken.OnlyVault.selector);
        nvda.mint(alice, 1);
    }

    function test_noStrayHype() public {
        vm.prank(alice);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_ownershipTwoStep() public {
        vault.transferOwnership(bob);
        vm.prank(bob);
        vault.acceptOwnership();
        assertEq(vault.owner(), bob);
    }

    function testFuzz_mintFee(uint96 hypeIn) public {
        vm.assume(hypeIn > 0 && hypeIn <= 100 ether);
        _mint(hypeIn, 1);
        uint256 fee = (uint256(hypeIn) * 10) / 10_000;
        assertEq(treasury.balance, uint256(hypeIn) - fee);
        assertEq(vault.feesAccrued(), fee);
    }
}
