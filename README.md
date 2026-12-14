# Educational Collateral-Backed Stablecoin (Foundry)

A complete, educational implementation of an **overcollateralized stablecoin** inspired by the design patterns taught by Patrick Collins (Cyfrin / Foundry courses).

> **Disclaimer**  
> This is an **educational project only**. The token is **not** guaranteed to maintain any peg. Real stablecoins require extensive audits, formal verification, insurance mechanisms, governance, and ongoing risk management. Do not use this code in production.

## Table of Contents

- [What are Stablecoins?](#what-are-stablecoins)
- [Categories of Stablecoins](#categories-of-stablecoins)
- [How this system works](#how-this-system-works)
- [Overcollateralization](#overcollateralization)
- [Mint & Burn](#mint--burn)
- [Health Factor & Liquidation](#health-factor--liquidation)
- [Price Oracles (Chainlink-style)](#price-oracles-chainlink-style)
- [Risks & Depeg scenarios](#risks--depeg-scenarios)
- [Project Structure](#project-structure)
- [Setup](#setup)
- [Build & Test](#build--test)
- [Deployment](#deployment)
- [Commands](#commands)

---

## What are Stablecoins?

Stablecoins are tokens designed to maintain a relatively stable value (commonly $1). They try to combine the stability of fiat with the transferability and programmability of crypto.

## Categories of Stablecoins

| Type                    | Backing                          | Examples              | Main risk                     |
|-------------------------|----------------------------------|-----------------------|-------------------------------|
| Fiat-backed             | Cash / T-bills off-chain         | USDC, USDT            | Custodial / regulatory        |
| Crypto-collateralized   | Overcollateralized crypto        | DAI, (this project)   | Collateral volatility         |
| Algorithmic             | Seigniorage / elastic supply     | (historical UST etc.) | Reflexivity / death spiral    |
| Hybrid                  | Mix of the above                 | FRAX (historically)   | Complexity                    |

This project implements a **crypto-collateralized (overcollateralized)** stablecoin.

## How this system works

1. User deposits allowed collateral (e.g. WETH) into the `StablecoinController`.
2. User mints `eUSD` (Educational USD) against that collateral.
3. The system requires the position to stay above a **liquidation threshold** (150% in this example).
4. If the value of collateral falls and the **health factor** drops below 1, anyone can **liquidate** the position.
5. Liquidators repay part of the debt and receive collateral at a discount (liquidation bonus).

```
User deposits WETH ──▶ Controller
User mints eUSD     ◀── Controller (only if health factor OK)
Price drops         ──▶ Health factor < 1
Liquidator covers debt and seizes collateral + bonus
```

## Overcollateralization

Because crypto prices are volatile, the system requires more collateral value than the stablecoin debt.

- **Liquidation Threshold** = 150%  
  Meaning: for every $100 of eUSD debt you need at least $150 of collateral value (after threshold adjustment).

This buffer absorbs price drops before a position becomes insolvent.

## Mint & Burn

- **Mint**: Increases the user’s debt and the total supply of eUSD. Only possible while health factor ≥ 1.
- **Burn**: Decreases debt. Users burn eUSD to free up collateral or improve their health factor.
- Only the `StablecoinController` is allowed to call `mint` on the `StableCoin` contract (ownership transferred at deployment).

## Health Factor & Liquidation

```
healthFactor = collateralValueInUsd / (eUSDDebt * liquidationThreshold / 100)
```

- `healthFactor ≥ 1e18` → position is safe
- `healthFactor < 1e18` → liquidatable

Liquidators:
1. Choose an undercollateralized user
2. Provide eUSD to cover part (or all) of the debt
3. Receive the corresponding collateral **plus a bonus** (10% in this example)

## Price Oracles (Chainlink-style)

The controller reads prices from an `AggregatorV3Interface` (Chainlink-compatible).

Protections implemented:
- Reject price ≤ 0
- Reject stale prices (older than `TIMEOUT` = 1 hour)
- Correct handling of feed decimals (typically 8) vs token decimals (typically 18)

In tests and local deploys a `MockV3Aggregator` is used so prices can be changed deterministically.

## Risks & Depeg scenarios

Even with overcollateralization, a stablecoin can lose its peg:

| Risk                        | Description                                                                 |
|-----------------------------|-----------------------------------------------------------------------------|
| Sharp collateral crash      | Price drops faster than liquidations can process → bad debt                 |
| Oracle failure / manipulation | Wrong prices → incorrect minting or unfair liquidations                   |
| Liquidity crisis            | Not enough liquidators or DEX liquidity to restore the peg                  |
| Smart-contract bug          | Reentrancy, accounting error, access-control flaw                           |
| Cascading liquidations      | Forced selling of collateral further drives price down                      |
| Governance / admin key risk | Malicious or compromised owner                                              |

**This educational token makes no guarantee of maintaining a $1 peg.**

---

## Project Structure

```
stablecoin-project/
├── src/
│   ├── StableCoin.sol              # ERC20 stablecoin (controlled mint/burn)
│   ├── StablecoinController.sol    # Collateral, mint, burn, liquidation engine
│   ├── interfaces/
│   │   └── AggregatorV3Interface.sol
│   └── mocks/
│       ├── MockV3Aggregator.sol
│       └── MockERC20.sol
├── test/
│   └── Stablecoin.t.sol
├── script/
│   └── DeployStablecoin.s.sol
├── foundry.toml
├── remappings.txt
├── .env.example
└── README.md
```

---

## Setup

```bash
cd stablecoin-project

forge install OpenZeppelin/openzeppelin-contracts
forge install foundry-rs/forge-std

cp .env.example .env
# Edit .env with your PRIVATE_KEY and RPC URLs
```

Never hardcode private keys.

---

## Build & Test

```bash
forge build
forge test
forge test -vvv
forge test --match-test test_Liquidation -vvvv
forge test --match-test testFuzz_
```

Tests cover:
- Deployment & ownership
- Authorized / unauthorized minting
- Collateral deposit & redeem
- Health-factor calculations
- Undercollateralized mint rejection
- Stale & invalid oracle prices
- Liquidation of undercollateralized positions
- Pause functionality
- Fuzz tests
- Basic supply invariant

---

## Deployment

### Anvil (local)

```bash
# Terminal 1
anvil

# Terminal 2
source .env
forge script script/DeployStablecoin.s.sol \
  --rpc-url http://127.0.0.1:8545 \
  --broadcast \
  -vvvv
```

### Sepolia

```bash
source .env

forge script script/DeployStablecoin.s.sol \
  --rpc-url $SEPOLIA_RPC_URL \
  --broadcast \
  --verify \
  -vvvv
```

The script deploys:
1. `StableCoin`
2. `StablecoinController`
3. Transfers ownership of the stablecoin to the controller
4. Mock WETH + Mock price feed (for educational / local use)
5. Registers the collateral token

On a real network you would replace the mocks with real WETH / Chainlink feed addresses and adjust the script accordingly.

---

## Commands

```bash
# Install
forge install OpenZeppelin/openzeppelin-contracts
forge install foundry-rs/forge-std

# Build & test
forge build
forge test
forge test -vvv

# Local node
anvil

# Deploy to Anvil
forge script script/DeployStablecoin.s.sol \
  --rpc-url http://127.0.0.1:8545 \
  --broadcast -vvvv

# Deploy to Sepolia
forge script script/DeployStablecoin.s.sol \
  --rpc-url $SEPOLIA_RPC_URL \
  --broadcast --verify -vvvv
```

---

## License

MIT
