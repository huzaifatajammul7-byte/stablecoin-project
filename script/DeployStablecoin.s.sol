// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {StableCoin} from "../src/StableCoin.sol";
import {StablecoinController} from "../src/StablecoinController.sol";
import {MockV3Aggregator} from "../src/mocks/MockV3Aggregator.sol";
import {MockERC20} from "../src/mocks/MockERC20.sol";

/**
 * @title DeployStablecoin
 * @notice Deploys the educational stablecoin system.
 *
 * On Anvil it also deploys a MockERC20 (WETH) and MockV3Aggregator for local testing.
 * On Sepolia you should pass real token + price feed addresses (or adapt the script).
 *
 * Usage:
 *   source .env
 *   forge script script/DeployStablecoin.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
 *   forge script script/DeployStablecoin.s.sol --rpc-url $SEPOLIA_RPC_URL --broadcast --verify
 */
contract DeployStablecoin is Script {
    // Default mock price: $2000 with 8 decimals
    int256 public constant DEFAULT_ETH_USD_PRICE = 2000e8;
    uint8 public constant FEED_DECIMALS = 8;
    uint8 public constant WETH_DECIMALS = 18;

    function run() external {
        uint256 deployerPrivateKey = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        console2.log("Deployer:", deployer);

        vm.startBroadcast(deployerPrivateKey);

        // 1. Deploy StableCoin (temporary owner = deployer)
        StableCoin stableCoin = new StableCoin(deployer);
        console2.log("StableCoin deployed at:", address(stableCoin));

        // 2. Deploy Controller
        StablecoinController controller = new StablecoinController(address(stableCoin));
        console2.log("Controller deployed at:", address(controller));

        // 3. Transfer StableCoin ownership to Controller
        stableCoin.transferOwnership(address(controller));
        console2.log("StableCoin ownership transferred to Controller");

        // 4. For local / educational deploys: also deploy mock collateral + price feed
        MockERC20 weth = new MockERC20("Wrapped Ether", "WETH", WETH_DECIMALS);
        MockV3Aggregator priceFeed = new MockV3Aggregator(FEED_DECIMALS, DEFAULT_ETH_USD_PRICE);

        console2.log("Mock WETH deployed at:", address(weth));
        console2.log("Mock Price Feed deployed at:", address(priceFeed));

        // 5. Configure collateral
        controller.setCollateralToken(address(weth), address(priceFeed), WETH_DECIMALS);
        console2.log("WETH configured as collateral");

        vm.stopBroadcast();

        console2.log("");
        console2.log("=== Deployment complete ===");
        console2.log("STABLE_COIN=", address(stableCoin));
        console2.log("CONTROLLER=", address(controller));
        console2.log("WETH=", address(weth));
        console2.log("PRICE_FEED=", address(priceFeed));
    }
}
