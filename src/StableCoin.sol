// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20Burnable, ERC20} from "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

/**
 * @title StableCoin
 * @notice Educational ERC20 stablecoin with controlled minting and burning.
 * @dev Only the owner (intended to be the StablecoinController) can mint.
 *      Users can burn their own tokens. The contract can be paused by the owner.
 *
 * IMPORTANT: This token is NOT guaranteed to maintain a peg. Peg stability
 * depends entirely on the collateralization and liquidation mechanisms in
 * the controller, market conditions, and oracle accuracy.
 */
contract StableCoin is ERC20Burnable, Ownable, Pausable {
    error StableCoin__MustBeMoreThanZero();
    error StableCoin__BurnAmountExceedsBalance();
    error StableCoin__NotZeroAddress();

    event Minted(address indexed to, uint256 amount);
    event Burned(address indexed from, uint256 amount);

    constructor(address initialOwner) ERC20("Educational USD", "eUSD") Ownable(initialOwner) {}

    /**
     * @notice Mint new stablecoins. Only callable by owner (the Controller).
     * @param to Recipient address
     * @param amount Amount to mint (18 decimals)
     */
    function mint(address to, uint256 amount) external onlyOwner whenNotPaused returns (bool) {
        if (to == address(0)) revert StableCoin__NotZeroAddress();
        if (amount == 0) revert StableCoin__MustBeMoreThanZero();

        _mint(to, amount);
        emit Minted(to, amount);
        return true;
    }

    /**
     * @notice Burn caller's own stablecoins.
     * @param amount Amount to burn
     */
    function burn(uint256 amount) public override whenNotPaused {
        if (amount == 0) revert StableCoin__MustBeMoreThanZero();
        uint256 balance = balanceOf(msg.sender);
        if (balance < amount) revert StableCoin__BurnAmountExceedsBalance();

        super.burn(amount);
        emit Burned(msg.sender, amount);
    }

    /**
     * @notice Burn tokens from a specific address (only owner / controller).
     * @dev Used by the controller during liquidation or redeem flows.
     */
    function burnFrom(address account, uint256 amount) public override onlyOwner whenNotPaused {
        if (amount == 0) revert StableCoin__MustBeMoreThanZero();
        // Controller is trusted; we do not require allowance here for gas efficiency
        // in the educational design. Production systems may require explicit allowance.
        _burn(account, amount);
        emit Burned(account, amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }
}
