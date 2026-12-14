// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {StableCoin} from "./StableCoin.sol";
import {AggregatorV3Interface} from "./interfaces/AggregatorV3Interface.sol";

/**
 * @title StablecoinController
 * @notice Educational overcollateralized stablecoin engine.
 * @dev Users deposit collateral (WETH-style ERC20), mint eUSD against it,
 *      must stay above a minimum collateralization ratio. Liquidators can
 *      liquidate undercollateralized positions.
 *
 *      This is an EDUCATIONAL implementation. It is NOT production-ready
 *      and does NOT guarantee any peg. Real systems require extensive audits,
 *      multi-collateral support, governance, insurance funds, etc.
 *
 * Key parameters (example values):
 * - Liquidation Threshold: 150% (LIQUIDATION_THRESHOLD = 150)
 * - Liquidation Bonus: 10% (LIQUIDATION_BONUS = 10)
 * - Min Health Factor: 1e18
 */
contract StablecoinController is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    // =============================================================
    //                       ERRORS
    // =============================================================
    error Controller__NeedsMoreThanZero();
    error Controller__TokenNotAllowed(address token);
    error Controller__TransferFailed();
    error Controller__BreaksHealthFactor(uint256 healthFactor);
    error Controller__MintFailed();
    error Controller__HealthFactorOk();
    error Controller__HealthFactorNotImproved();
    error Controller__StalePrice();
    error Controller__InvalidPrice();
    error Controller__NotAllowedToken();
    error Controller__InsufficientCollateral();

    // =============================================================
    //                       TYPES
    // =============================================================
    struct TokenConfig {
        address priceFeed;
        uint8 decimals;
        bool allowed;
    }

    // =============================================================
    //                    STATE VARIABLES
    // =============================================================
    mapping(address token => TokenConfig) private s_tokenConfig;
    mapping(address user => mapping(address token => uint256 amount)) private s_collateralDeposited;
    mapping(address user => uint256 amount) private s_eUSDMinted;

    address[] private s_collateralTokens;

    StableCoin private immutable i_stableCoin;

    // Precision constants
    uint256 private constant PRECISION = 1e18;
    uint256 private constant ADDITIONAL_FEED_PRECISION = 1e10; // Chainlink USD feeds often 8 decimals
    uint256 private constant LIQUIDATION_THRESHOLD = 150;      // 150% = overcollateralized
    uint256 private constant LIQUIDATION_PRECISION = 100;
    uint256 private constant MIN_HEALTH_FACTOR = 1e18;
    uint256 private constant LIQUIDATION_BONUS = 10;           // 10% bonus to liquidator

    // Oracle staleness (example: 1 hour)
    uint256 private constant TIMEOUT = 3600;

    // =============================================================
    //                       EVENTS
    // =============================================================
    event CollateralDeposited(address indexed user, address indexed token, uint256 amount);
    event CollateralRedeemed(
        address indexed redeemedFrom, address indexed redeemedTo, address indexed token, uint256 amount
    );
    event Minted(address indexed user, uint256 amount);
    event Burned(address indexed user, uint256 amount);
    event Liquidated(
        address indexed collateralToken,
        address indexed user,
        address indexed liquidator,
        uint256 debtToCover,
        uint256 liquidatedCollateral
    );

    // =============================================================
    //                     CONSTRUCTOR
    // =============================================================
    constructor(address stableCoinAddress) Ownable(msg.sender) {
        i_stableCoin = StableCoin(stableCoinAddress);
    }

    // =============================================================
    //                  EXTERNAL FUNCTIONS
    // =============================================================

    /**
     * @notice Deposit collateral and mint eUSD in one transaction.
     */
    function depositCollateralAndMint(
        address tokenCollateral,
        uint256 amountCollateral,
        uint256 amountToMint
    ) external {
        depositCollateral(tokenCollateral, amountCollateral);
        mintEUSD(amountToMint);
    }

    /**
     * @notice Deposit collateral tokens.
     */
    function depositCollateral(address tokenCollateral, uint256 amountCollateral)
        public
        nonReentrant
        moreThanZero(amountCollateral)
        isAllowedToken(tokenCollateral)
    {
        s_collateralDeposited[msg.sender][tokenCollateral] += amountCollateral;
        emit CollateralDeposited(msg.sender, tokenCollateral, amountCollateral);

        IERC20(tokenCollateral).safeTransferFrom(msg.sender, address(this), amountCollateral);
    }

    /**
     * @notice Redeem collateral for eUSD (burn eUSD then withdraw collateral).
     */
    function redeemCollateralForEUSD(
        address tokenCollateral,
        uint256 amountCollateral,
        uint256 amountEUSDToBurn
    ) external {
        burnEUSD(amountEUSDToBurn);
        redeemCollateral(tokenCollateral, amountCollateral);
    }

    /**
     * @notice Redeem (withdraw) collateral. Health factor must remain above minimum.
     */
    function redeemCollateral(address tokenCollateral, uint256 amountCollateral)
        public
        nonReentrant
        moreThanZero(amountCollateral)
        isAllowedToken(tokenCollateral)
    {
        _redeemCollateral(msg.sender, msg.sender, tokenCollateral, amountCollateral);
        _revertIfHealthFactorIsBroken(msg.sender);
    }

    /**
     * @notice Mint eUSD against deposited collateral.
     */
    function mintEUSD(uint256 amountEUSDToMint)
        public
        nonReentrant
        moreThanZero(amountEUSDToMint)
    {
        s_eUSDMinted[msg.sender] += amountEUSDToMint;
        _revertIfHealthFactorIsBroken(msg.sender);

        bool minted = i_stableCoin.mint(msg.sender, amountEUSDToMint);
        if (!minted) revert Controller__MintFailed();

        emit Minted(msg.sender, amountEUSDToMint);
    }

    /**
     * @notice Burn caller's eUSD (reduces debt).
     */
    function burnEUSD(uint256 amount) public moreThanZero(amount) {
        _burnEUSD(amount, msg.sender, msg.sender);
        // Burning improves health factor, so no need to check
    }

    /**
     * @notice Liquidate an undercollateralized user.
     * @param collateral The collateral token to seize
     * @param user The undercollateralized user
     * @param debtToCover Amount of eUSD debt to cover (burn)
     */
    function liquidate(address collateral, address user, uint256 debtToCover)
        external
        nonReentrant
        moreThanZero(debtToCover)
        isAllowedToken(collateral)
    {
        uint256 startingUserHealthFactor = _healthFactor(user);
        if (startingUserHealthFactor >= MIN_HEALTH_FACTOR) {
            revert Controller__HealthFactorOk();
        }

        // How much collateral to seize (including bonus)
        uint256 tokenAmountFromDebtCovered = getTokenAmountFromUsd(collateral, debtToCover);
        uint256 bonusCollateral = (tokenAmountFromDebtCovered * LIQUIDATION_BONUS) / LIQUIDATION_PRECISION;
        uint256 totalCollateralToRedeem = tokenAmountFromDebtCovered + bonusCollateral;

        // The user may not have enough collateral to cover the bonus
        if (totalCollateralToRedeem > s_collateralDeposited[user][collateral]) {
            revert Controller__InsufficientCollateral();
        }

        _redeemCollateral(user, msg.sender, collateral, totalCollateralToRedeem);
        _burnEUSD(debtToCover, user, msg.sender);

        uint256 endingUserHealthFactor = _healthFactor(user);
        if (endingUserHealthFactor <= startingUserHealthFactor) {
            revert Controller__HealthFactorNotImproved();
        }

        _revertIfHealthFactorIsBroken(msg.sender);

        emit Liquidated(collateral, user, msg.sender, debtToCover, totalCollateralToRedeem);
    }

    // =============================================================
    //                  ADMIN FUNCTIONS
    // =============================================================

    /**
     * @notice Add or update a collateral token and its price feed.
     * @param token Collateral token address
     * @param priceFeed Chainlink-style AggregatorV3 address
     * @param tokenDecimals Decimals of the collateral token (usually 18)
     */
    function setCollateralToken(address token, address priceFeed, uint8 tokenDecimals) external onlyOwner {
        if (token == address(0) || priceFeed == address(0)) revert Controller__NotAllowedToken();

        bool alreadyAdded = s_tokenConfig[token].allowed;
        s_tokenConfig[token] = TokenConfig({priceFeed: priceFeed, decimals: tokenDecimals, allowed: true});

        if (!alreadyAdded) {
            s_collateralTokens.push(token);
        }
    }

    // =============================================================
    //               PRIVATE / INTERNAL FUNCTIONS
    // =============================================================

    function _burnEUSD(uint256 amountEUSDToBurn, address onBehalfOf, address eUSDFrom) private {
        s_eUSDMinted[onBehalfOf] -= amountEUSDToBurn;

        // Pull eUSD from liquidator / user and burn it
        IERC20(address(i_stableCoin)).safeTransferFrom(eUSDFrom, address(this), amountEUSDToBurn);
        i_stableCoin.burnFrom(address(this), amountEUSDToBurn);

        emit Burned(onBehalfOf, amountEUSDToBurn);
    }

    function _redeemCollateral(
        address from,
        address to,
        address tokenCollateral,
        uint256 amountCollateral
    ) private {
        s_collateralDeposited[from][tokenCollateral] -= amountCollateral;
        emit CollateralRedeemed(from, to, tokenCollateral, amountCollateral);

        IERC20(tokenCollateral).safeTransfer(to, amountCollateral);
    }

    function _getAccountInformation(address user)
        private
        view
        returns (uint256 totalEUSDMinted, uint256 collateralValueInUsd)
    {
        totalEUSDMinted = s_eUSDMinted[user];
        collateralValueInUsd = getAccountCollateralValue(user);
    }

    /**
     * @notice Health factor = (collateral value * liquidation threshold) / debt
     *         Returns type(uint256).max if user has zero debt.
     */
    function _healthFactor(address user) private view returns (uint256) {
        (uint256 totalEUSDMinted, uint256 collateralValueInUsd) = _getAccountInformation(user);
        return _calculateHealthFactor(totalEUSDMinted, collateralValueInUsd);
    }

    function _calculateHealthFactor(uint256 totalEUSDMinted, uint256 collateralValueInUsd)
        internal
        pure
        returns (uint256)
    {
        if (totalEUSDMinted == 0) return type(uint256).max;
        // 150% threshold: debt must be at most collateralValue / 1.5
        return (collateralValueInUsd * LIQUIDATION_PRECISION * PRECISION)
            / (totalEUSDMinted * LIQUIDATION_THRESHOLD);
    }

    function _revertIfHealthFactorIsBroken(address user) internal view {
        uint256 userHealthFactor = _healthFactor(user);
        if (userHealthFactor < MIN_HEALTH_FACTOR) {
            revert Controller__BreaksHealthFactor(userHealthFactor);
        }
    }

    // =============================================================
    //                    VIEW / PURE FUNCTIONS
    // =============================================================

    function getTokenAmountFromUsd(address token, uint256 usdAmountInWei) public view returns (uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_tokenConfig[token].priceFeed);
        (, int256 price,, uint256 updatedAt,) = priceFeed.latestRoundData();
        _validatePrice(price, updatedAt);

        // usdAmountInWei / (price * 1e10)  adjusted for token decimals
        uint8 tokenDecimals = s_tokenConfig[token].decimals;
        return (usdAmountInWei * (10 ** tokenDecimals)) / (uint256(price) * ADDITIONAL_FEED_PRECISION);
    }

    function getAccountCollateralValue(address user) public view returns (uint256 totalCollateralValueInUsd) {
        for (uint256 i = 0; i < s_collateralTokens.length; i++) {
            address token = s_collateralTokens[i];
            uint256 amount = s_collateralDeposited[user][token];
            totalCollateralValueInUsd += getUsdValue(token, amount);
        }
    }

    function getUsdValue(address token, uint256 amount) public view returns (uint256) {
        AggregatorV3Interface priceFeed = AggregatorV3Interface(s_tokenConfig[token].priceFeed);
        (, int256 price,, uint256 updatedAt,) = priceFeed.latestRoundData();
        _validatePrice(price, updatedAt);

        uint8 tokenDecimals = s_tokenConfig[token].decimals;
        // (price * 1e10 * amount) / 10^tokenDecimals
        return ((uint256(price) * ADDITIONAL_FEED_PRECISION) * amount) / (10 ** tokenDecimals);
    }

    function _validatePrice(int256 price, uint256 updatedAt) private view {
        if (price <= 0) revert Controller__InvalidPrice();
        if (block.timestamp - updatedAt > TIMEOUT) revert Controller__StalePrice();
    }

    function getHealthFactor(address user) external view returns (uint256) {
        return _healthFactor(user);
    }

    function getCollateralBalanceOfUser(address user, address token) external view returns (uint256) {
        return s_collateralDeposited[user][token];
    }

    function getEUSDMinted(address user) external view returns (uint256) {
        return s_eUSDMinted[user];
    }

    function getCollateralTokens() external view returns (address[] memory) {
        return s_collateralTokens;
    }

    function getLiquidationThreshold() external pure returns (uint256) {
        return LIQUIDATION_THRESHOLD;
    }

    function getMinHealthFactor() external pure returns (uint256) {
        return MIN_HEALTH_FACTOR;
    }

    function getStableCoin() external view returns (address) {
        return address(i_stableCoin);
    }

    function calculateHealthFactor(uint256 totalEUSDMinted, uint256 collateralValueInUsd)
        external
        pure
        returns (uint256)
    {
        return _calculateHealthFactor(totalEUSDMinted, collateralValueInUsd);
    }

    // =============================================================
    //                       MODIFIERS
    // =============================================================
    modifier moreThanZero(uint256 amount) {
        if (amount == 0) revert Controller__NeedsMoreThanZero();
        _;
    }

    modifier isAllowedToken(address token) {
        if (!s_tokenConfig[token].allowed) revert Controller__TokenNotAllowed(token);
        _;
    }
}
