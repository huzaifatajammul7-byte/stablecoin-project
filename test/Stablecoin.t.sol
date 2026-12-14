// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {StableCoin} from "../src/StableCoin.sol";
import {StablecoinController} from "../src/StablecoinController.sol";
import {MockV3Aggregator} from "../src/mocks/MockV3Aggregator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

contract StablecoinTest is Test {
    StableCoin public stableCoin;
    StablecoinController public controller;
    MockV3Aggregator public ethUsdPriceFeed;
    MockERC20 public weth;

    address public owner = makeAddr("owner");
    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public liquidator = makeAddr("liquidator");

    // $2000 / ETH with 8 decimals (Chainlink style)
    int256 public constant ETH_USD_PRICE = 2000e8;
    uint8 public constant FEED_DECIMALS = 8;
    uint8 public constant WETH_DECIMALS = 18;

    uint256 public constant STARTING_WETH_BALANCE = 100 ether;
    uint256 public constant COLLATERAL_AMOUNT = 10 ether; // $20,000 at $2000/ETH
    uint256 public constant AMOUNT_TO_MINT = 5000e18;     // $5,000 eUSD → well overcollateralized

    function setUp() public {
        vm.startPrank(owner);

        // Deploy price feed at $2000
        ethUsdPriceFeed = new MockV3Aggregator(FEED_DECIMALS, ETH_USD_PRICE);

        // Deploy mock WETH
        weth = new MockERC20("Wrapped Ether", "WETH", WETH_DECIMALS);

        // Deploy stablecoin (owner is temporarily the deployer)
        stableCoin = new StableCoin(owner);

        // Deploy controller
        controller = new StablecoinController(address(stableCoin));

        // Transfer ownership of StableCoin to the Controller so only it can mint
        stableCoin.transferOwnership(address(controller));

        // Configure WETH as allowed collateral
        controller.setCollateralToken(address(weth), address(ethUsdPriceFeed), WETH_DECIMALS);

        vm.stopPrank();

        // Fund users with WETH
        weth.mint(alice, STARTING_WETH_BALANCE);
        weth.mint(bob, STARTING_WETH_BALANCE);
        weth.mint(liquidator, STARTING_WETH_BALANCE);
    }

    // =============================================================
    //                     HELPER FUNCTIONS
    // =============================================================

    function _depositAndMint(address user, uint256 collateral, uint256 mintAmount) internal {
        vm.startPrank(user);
        weth.approve(address(controller), collateral);
        controller.depositCollateralAndMint(address(weth), collateral, mintAmount);
        vm.stopPrank();
    }

    // =============================================================
    //                     DEPLOYMENT TESTS
    // =============================================================

    function test_Deployment() public view {
        assertEq(stableCoin.name(), "Educational USD");
        assertEq(stableCoin.symbol(), "eUSD");
        assertEq(stableCoin.decimals(), 18);
        assertEq(stableCoin.owner(), address(controller));
        assertEq(controller.getStableCoin(), address(stableCoin));
        assertEq(controller.getLiquidationThreshold(), 150);
        assertEq(controller.getMinHealthFactor(), 1e18);
    }

    // =============================================================
    //                     MINT / BURN TESTS
    // =============================================================

    function test_AuthorizedMint() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);

        assertEq(stableCoin.balanceOf(alice), AMOUNT_TO_MINT);
        assertEq(controller.getEUSDMinted(alice), AMOUNT_TO_MINT);
        assertEq(controller.getCollateralBalanceOfUser(alice, address(weth)), COLLATERAL_AMOUNT);
    }

    function test_UnauthorizedMintReverts() public {
        // Direct mint on StableCoin should fail (only controller/owner)
        vm.prank(alice);
        vm.expectRevert();
        stableCoin.mint(alice, 100e18);
    }

    function test_Burn() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);

        vm.startPrank(alice);
        // Approve controller to pull eUSD for burning
        stableCoin.approve(address(controller), AMOUNT_TO_MINT / 2);
        controller.burnEUSD(AMOUNT_TO_MINT / 2);
        vm.stopPrank();

        assertEq(stableCoin.balanceOf(alice), AMOUNT_TO_MINT / 2);
        assertEq(controller.getEUSDMinted(alice), AMOUNT_TO_MINT / 2);
    }

    // =============================================================
    //                  COLLATERAL TESTS
    // =============================================================

    function test_DepositCollateral() public {
        vm.startPrank(alice);
        weth.approve(address(controller), COLLATERAL_AMOUNT);
        controller.depositCollateral(address(weth), COLLATERAL_AMOUNT);
        vm.stopPrank();

        assertEq(controller.getCollateralBalanceOfUser(alice, address(weth)), COLLATERAL_AMOUNT);
        assertEq(weth.balanceOf(address(controller)), COLLATERAL_AMOUNT);
    }

    function test_RedeemCollateral() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);

        // Burn all debt first so we can redeem everything
        vm.startPrank(alice);
        stableCoin.approve(address(controller), AMOUNT_TO_MINT);
        controller.burnEUSD(AMOUNT_TO_MINT);
        controller.redeemCollateral(address(weth), COLLATERAL_AMOUNT);
        vm.stopPrank();

        assertEq(controller.getCollateralBalanceOfUser(alice, address(weth)), 0);
        assertEq(weth.balanceOf(alice), STARTING_WETH_BALANCE);
    }

    function test_CannotRedeemIfBreaksHealthFactor() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);

        // Try to redeem almost all collateral while still having debt
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(StablecoinController.Controller__BreaksHealthFactor.selector, 0));
        controller.redeemCollateral(address(weth), COLLATERAL_AMOUNT);
    }

    // =============================================================
    //               HEALTH FACTOR / COLLATERAL RATIO
    // =============================================================

    function test_HealthFactorAfterMint() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);

        // Collateral value = 10 ETH * $2000 = $20,000
        // Debt = $5,000
        // Health factor = 20000 / (5000 * 150 / 100) = 20000 / 7500 ≈ 2.666e18
        uint256 hf = controller.getHealthFactor(alice);
        assertEq(hf, 2666666666666666666);
    }

    function test_UndercollateralizedMintReverts() public {
        // Deposit 1 ETH = $2000, try to mint $2000 eUSD
        // At 150% threshold, max mint ≈ $2000 * 100/150 ≈ $1333
        vm.startPrank(alice);
        weth.approve(address(controller), 1 ether);
        controller.depositCollateral(address(weth), 1 ether);

        vm.expectRevert(); // BreaksHealthFactor
        controller.mintEUSD(2000e18);
        vm.stopPrank();
    }

    // =============================================================
    //                     ORACLE TESTS
    // =============================================================

    function test_OraclePriceUsedCorrectly() public {
        uint256 usdValue = controller.getUsdValue(address(weth), 1 ether);
        // 1 ETH * $2000 = $2000e18
        assertEq(usdValue, 2000e18);
    }

    function test_StaleOracleReverts() public {
        // Move time forward so we can report a timestamp 2 hours in the past
        vm.warp(10_000);
        ethUsdPriceFeed.updateRoundData(1, ETH_USD_PRICE, block.timestamp - 7200); // 2 hours ago

        vm.startPrank(alice);
        weth.approve(address(controller), 1 ether);
        // Any action that reads the price should revert
        vm.expectRevert(StablecoinController.Controller__StalePrice.selector);
        controller.depositCollateralAndMint(address(weth), 1 ether, 100e18);
        vm.stopPrank();
    }

    function test_InvalidPriceReverts() public {
        ethUsdPriceFeed.updateAnswer(0);

        vm.startPrank(alice);
        weth.approve(address(controller), 1 ether);
        vm.expectRevert(StablecoinController.Controller__InvalidPrice.selector);
        controller.depositCollateralAndMint(address(weth), 1 ether, 100e18);
        vm.stopPrank();
    }

    function test_PriceDropBreaksHealthFactor() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);
        assertGe(controller.getHealthFactor(alice), 1e18);

        // Crash ETH price to $100
        ethUsdPriceFeed.updateAnswer(100e8);

        // 10 ETH * $100 = $1000 collateral
        // Debt $5000 → HF = (1000 * 1.5) / 5000 = 0.3e18 < 1e18
        uint256 hf = controller.getHealthFactor(alice);
        assertLt(hf, 1e18);
    }

    // =============================================================
    //                   LIQUIDATION TESTS
    // =============================================================

    function test_Liquidation() public {
        // Alice deposits 20 ETH so the liquidator can seize debt + bonus
        _depositAndMint(alice, 20 ether, AMOUNT_TO_MINT);

        // Crash price so Alice becomes liquidatable
        // (a partial crash: a deep crash creates bad debt that a partial
        // liquidation can never improve, and the controller rejects those)
        ethUsdPriceFeed.updateAnswer(300e8); // $300 / ETH

        assertLt(controller.getHealthFactor(alice), 1e18);

        // Liquidator needs eUSD to cover debt. Mint some for liquidator under healthy conditions.
        // First restore price temporarily so liquidator can mint, then crash again.
        ethUsdPriceFeed.updateAnswer(ETH_USD_PRICE);
        // Liquidator must stay healthy at the crashed price, so keep the mint small
        _depositAndMint(liquidator, 50 ether, 1000e18);
        ethUsdPriceFeed.updateAnswer(300e8);

        uint256 debtToCover = 1000e18; // cover $1000 of Alice's debt

        vm.startPrank(liquidator);
        stableCoin.approve(address(controller), debtToCover);
        controller.liquidate(address(weth), alice, debtToCover);
        vm.stopPrank();

        // Alice's debt should have decreased
        assertEq(controller.getEUSDMinted(alice), AMOUNT_TO_MINT - debtToCover);
        // Liquidator received collateral (plus bonus)
        assertGt(weth.balanceOf(liquidator), STARTING_WETH_BALANCE - 50 ether);
    }

    function test_CannotLiquidateHealthyUser() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);

        vm.prank(liquidator);
        vm.expectRevert(StablecoinController.Controller__HealthFactorOk.selector);
        controller.liquidate(address(weth), alice, 100e18);
    }

    // =============================================================
    //                      PAUSE TESTS
    // =============================================================

    function test_PausePreventsMint() public {
        // Controller owns StableCoin, so we need to prank as controller to pause
        // For educational simplicity we pause via the controller's ownership.
        // In this design StableCoin.pause is onlyOwner → controller.
        // We can call it by pranking the controller address (not realistic but works for test).
        vm.prank(address(controller));
        stableCoin.pause();

        vm.startPrank(alice);
        weth.approve(address(controller), COLLATERAL_AMOUNT);
        // deposit still works (controller side), but mint on StableCoin will revert whenPaused
        controller.depositCollateral(address(weth), COLLATERAL_AMOUNT);

        vm.expectRevert(); // EnforcedPause
        controller.mintEUSD(100e18);
        vm.stopPrank();
    }

    // =============================================================
    //                       FUZZ TESTS
    // =============================================================

    function testFuzz_DepositAndMint(uint256 collateral, uint256 mintAmount) public {
        // Bound to reasonable values so we stay overcollateralized at $2000/ETH
        collateral = bound(collateral, 1 ether, 50 ether);
        // Max mint roughly collateralValue * 100/150
        uint256 maxMint = (collateral * 2000e18 * 100) / (150 * 1e18);
        mintAmount = bound(mintAmount, 1e18, maxMint);

        weth.mint(alice, collateral); // ensure balance

        vm.startPrank(alice);
        weth.approve(address(controller), collateral);
        controller.depositCollateralAndMint(address(weth), collateral, mintAmount);
        vm.stopPrank();

        assertEq(stableCoin.balanceOf(alice), mintAmount);
        assertGe(controller.getHealthFactor(alice), 1e18);
    }

    function testFuzz_HealthFactorNeverZeroWhenNoDebt(uint256 collateral) public {
        collateral = bound(collateral, 0, 100 ether);
        if (collateral > 0) {
            weth.mint(alice, collateral);
            vm.startPrank(alice);
            weth.approve(address(controller), collateral);
            controller.depositCollateral(address(weth), collateral);
            vm.stopPrank();
        }
        // No debt → health factor should be max
        assertEq(controller.getHealthFactor(alice), type(uint256).max);
    }

    // =============================================================
    //                    INVARIANT HELPERS
    // =============================================================

    function test_Invariant_TotalSupplyEqualsTotalMinted() public {
        _depositAndMint(alice, COLLATERAL_AMOUNT, AMOUNT_TO_MINT);
        _depositAndMint(bob, COLLATERAL_AMOUNT, AMOUNT_TO_MINT / 2);

        uint256 totalMinted = controller.getEUSDMinted(alice) + controller.getEUSDMinted(bob);
        assertEq(stableCoin.totalSupply(), totalMinted);
    }
}
