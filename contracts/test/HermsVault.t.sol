// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {HermsVault} from "../src/HermsVault.sol";
import {HermsToken} from "../src/HermsToken.sol";

contract MockUSDC {
    string public constant symbol = "USDC";
    uint8 public constant decimals = 6;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 v) external {
        balanceOf[to] += v;
    }

    function approve(address s, uint256 v) external returns (bool) {
        allowance[msg.sender][s] = v;
        return true;
    }

    function transfer(address to, uint256 v) external returns (bool) {
        require(balanceOf[msg.sender] >= v, "bal");
        balanceOf[msg.sender] -= v;
        balanceOf[to] += v;
        return true;
    }

    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        require(allowance[f][msg.sender] >= v, "allow");
        require(balanceOf[f] >= v, "bal");
        allowance[f][msg.sender] -= v;
        balanceOf[f] -= v;
        balanceOf[to] += v;
        return true;
    }
}

contract HermsVaultTest is Test {
    HermsVault vault;
    HermsToken nvda;
    MockUSDC usdc;
    bytes32 constant NVDA = "NVDA";
    HermsVault.Asset constant HYPE = HermsVault.Asset.HYPE;
    HermsVault.Asset constant USD = HermsVault.Asset.USDC;

    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address hl = makeAddr("hl");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        usdc = new MockUSDC();
        vault = new HermsVault(keeper, treasury, hl, address(usdc));
        nvda = HermsToken(vault.addMarket(NVDA, "Herms NVIDIA", "eNVDA"));
        vault.setMarketOpen(NVDA, true);
        vm.deal(alice, 100 ether);
        vm.deal(keeper, 100 ether);
        usdc.mint(alice, 10_000e6);
        usdc.mint(keeper, 10_000e6);
        vm.prank(keeper);
        usdc.approve(address(vault), type(uint256).max);
    }

    function _mint(uint256 hypeIn, uint256 tokensOut) internal returns (uint256 id) {
        vm.prank(alice);
        id = vault.requestMint{value: hypeIn}(NVDA, tokensOut);
        vm.prank(keeper);
        vault.fulfillMint(id, tokensOut);
    }

    function _mintUsdc(uint256 usdcIn, uint256 tokensOut) internal returns (uint256 id) {
        vm.startPrank(alice);
        usdc.approve(address(vault), usdcIn);
        id = vault.requestMintUsdc(NVDA, usdcIn, tokensOut);
        vm.stopPrank();
        vm.prank(keeper);
        vault.fulfillMint(id, tokensOut);
    }

    // ---------------------------------------------------------------- constructor
    function test_usdcMustBeContract() public {
        vm.expectRevert(HermsVault.ZeroAddress.selector);
        new HermsVault(keeper, treasury, hl, bob);
    }

    // ---------------------------------------------------------------- mint with HYPE
    function test_mintFlow() public {
        uint256 id = _mint(10 ether, 2 ether);
        assertEq(nvda.balanceOf(alice), 2 ether);
        assertEq(treasury.balance, 10 ether - 0.01 ether);
        assertEq(vault.feesHype(), 0.01 ether);
        HermsVault.Request memory r = vault.getRequest(id);
        assertEq(uint256(r.status), uint256(HermsVault.Status.Filled));
        assertEq(uint256(r.asset), uint256(HYPE));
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
        vm.prank(alice);
        vm.expectRevert(HermsVault.MarketClosed.selector);
        vault.requestMintUsdc(NVDA, 1e6, 1);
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

    // ---------------------------------------------------------------- mint with USDC
    function test_mintUsdcFlow() public {
        _mintUsdc(1000e6, 5 ether);
        assertEq(nvda.balanceOf(alice), 5 ether);
        assertEq(usdc.balanceOf(treasury), 1000e6 - 1e6); // 0.10% fee
        assertEq(vault.feesUsdc(), 1e6);
        assertEq(usdc.balanceOf(address(vault)), 1e6);
    }

    function test_mintUsdcNeedsApproval() public {
        vm.prank(alice);
        vm.expectRevert(HermsVault.TransferFailed.selector);
        vault.requestMintUsdc(NVDA, 100e6, 1);
    }

    function test_cancelUsdcMintRefundsUsdc() public {
        vm.startPrank(alice);
        usdc.approve(address(vault), 300e6);
        uint256 id = vault.requestMintUsdc(NVDA, 300e6, 1);
        vm.warp(block.timestamp + 15 minutes);
        vault.cancel(id);
        vm.stopPrank();
        assertEq(usdc.balanceOf(alice), 10_000e6);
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
    function test_redeemToHype() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 1 ether);
        uint256 id = vault.requestRedeem(NVDA, 1 ether, 4 ether, HYPE);
        vm.stopPrank();
        assertEq(nvda.balanceOf(address(vault)), 1 ether);

        uint256 before = alice.balance;
        vm.prank(keeper);
        vault.fulfillRedeem{value: 5 ether}(id, 5 ether);
        assertEq(alice.balance, before + 5 ether - 0.005 ether);
        assertEq(nvda.totalSupply(), 1 ether);
        assertEq(vault.feesHype(), 0.01 ether + 0.005 ether);
    }

    function test_redeemToUsdc() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 1 ether);
        uint256 id = vault.requestRedeem(NVDA, 1 ether, 190e6, USD);
        vm.stopPrank();
        uint256 before = usdc.balanceOf(alice);
        vm.prank(keeper);
        vault.fulfillRedeem(id, 200e6);
        assertEq(usdc.balanceOf(alice) - before, 200e6 - 0.2e6);
        assertEq(vault.feesUsdc(), 0.2e6);
        assertEq(nvda.totalSupply(), 1 ether);
    }

    function test_redeemUsdcRejectsHypeValue() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 1 ether);
        uint256 id = vault.requestRedeem(NVDA, 1 ether, 1, USD);
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(HermsVault.WrongValue.selector);
        vault.fulfillRedeem{value: 1 ether}(id, 200e6);
    }

    function test_redeemWrongValueReverts() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 1 ether);
        uint256 id = vault.requestRedeem(NVDA, 1 ether, 1, HYPE);
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(HermsVault.WrongValue.selector);
        vault.fulfillRedeem{value: 1 ether}(id, 2 ether);
    }

    function test_redeemCancelReturnsTokens() public {
        _mint(10 ether, 2 ether);
        vm.startPrank(alice);
        nvda.approve(address(vault), 2 ether);
        uint256 id = vault.requestRedeem(NVDA, 2 ether, 1, USD);
        vm.warp(block.timestamp + 15 minutes);
        vault.cancel(id);
        vm.stopPrank();
        assertEq(nvda.balanceOf(alice), 2 ether);
    }

    // ---------------------------------------------------------------- admin
    function test_feesWithdrawOnlyFees() public {
        _mint(10 ether, 1 ether);
        _mintUsdc(1000e6, 1 ether);
        vm.prank(alice);
        vault.requestMint{value: 5 ether}(NVDA, 1); // pending HYPE must stay
        vm.startPrank(alice);
        usdc.approve(address(vault), 50e6);
        vault.requestMintUsdc(NVDA, 50e6, 1); // pending USDC must stay
        vm.stopPrank();
        vault.withdrawFees(bob);
        assertEq(bob.balance, 0.01 ether);
        assertEq(usdc.balanceOf(bob), 1e6);
        assertEq(address(vault).balance, 5 ether);
        assertEq(usdc.balanceOf(address(vault)), 50e6);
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
        assertEq(vault.feesHype(), fee);
    }

    function testFuzz_mintUsdcFee(uint64 usdcIn) public {
        vm.assume(usdcIn > 0 && usdcIn <= 10_000e6);
        _mintUsdc(usdcIn, 1);
        uint256 fee = (uint256(usdcIn) * 10) / 10_000;
        assertEq(usdc.balanceOf(treasury), uint256(usdcIn) - fee);
        assertEq(vault.feesUsdc(), fee);
    }
}
