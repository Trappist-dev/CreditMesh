# CreditMesh

A Stacks smart contract that computes on-chain creditworthiness scores for DeFi borrowers by weighting three independently tracked dimensions: repayment history, collateral discipline, and utilization ratio. Scores range from 0 to 1000 and are mapped to human-readable credit tiers that downstream lending protocols can query directly.

---

## Table of Contents

- [Overview](#overview)
- [Scoring Model](#scoring-model)
  - [Repayment History](#repayment-history)
  - [Collateral Discipline](#collateral-discipline)
  - [Utilization Ratio](#utilization-ratio)
  - [Credit Tiers](#credit-tiers)
- [Features](#features)
- [Contract Architecture](#contract-architecture)
  - [Data Structures](#data-structures)
  - [Error Codes](#error-codes)
- [Public Functions](#public-functions)
  - [Oracle Management](#oracle-management)
  - [Borrower Registration](#borrower-registration)
  - [Data Ingestion](#data-ingestion)
- [Read-Only Functions](#read-only-functions)
- [Installation](#installation)
  - [Prerequisites](#prerequisites)
  - [Setup](#setup)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
  - [Testnet](#testnet)
  - [Mainnet](#mainnet)
- [Integration Guide](#integration-guide)
- [Security Considerations](#security-considerations)
- [License](#license)

---

## Overview

CreditMesh provides a permissioned oracle system combined with a deterministic scoring engine. Authorized oracles (data reporters) push repayment events, collateral observations, and utilization snapshots on-chain. The contract recalculates and caches a borrower's score on every update, making reads cheap for integrators.

New borrowers begin at a neutral score of **500** (half the maximum in each sub-component) until real data arrives. This prevents cold-start discrimination while still reflecting that no track record exists.

---

## Scoring Model

The total score is the sum of three sub-scores, each capped at an independent maximum.

| Component            | Weight | Maximum Points |
|----------------------|--------|----------------|
| Repayment History    | 45%    | 450            |
| Collateral Discipline| 30%    | 300            |
| Utilization Ratio    | 25%    | 250            |
| **Total**            | 100%   | **1000**       |

All ratios are expressed in **basis points** (bp) where 10 000 bp = 100%.

### Repayment History

Calculated from the on-time repayment rate: `on-time-repayments * 10000 / total-loans`.

| On-Time Rate   | Points Awarded |
|----------------|----------------|
| 100%           | 450            |
| 95% - 99.99%   | 391            |
| 90% - 94.99%   | 315            |
| 80% - 89.99%   | 225            |
| 70% - 79.99%   | 90             |
| < 70%          | 0              |
| No history     | 225 (neutral)  |

Defaults are counted as non-repaid loans against the total loan count.

### Collateral Discipline

Based on the running average collateral ratio maintained across all observed positions.

| Average Collateral Ratio | Points Awarded |
|--------------------------|----------------|
| >= 150%                  | 300            |
| 130% - 149.99%           | 240            |
| 110% - 129.99%           | 180            |
| 100% - 109.99%           | 90             |
| < 100% (under-collateral)| 0              |
| No observations          | 150 (neutral)  |

### Utilization Ratio

Based on the running average utilization ratio across all active and historical positions.

| Average Utilization | Points Awarded |
|---------------------|----------------|
| <= 20%              | 250            |
| 20.01% - 40%        | 200            |
| 40.01% - 60%        | 150            |
| 60.01% - 80%        | 75             |
| > 80%               | 0              |
| No observations     | 125 (neutral)  |

### Credit Tiers

Total scores map to the following human-readable tiers.

| Tier      | Score Range |
|-----------|-------------|
| Platinum  | 850 - 1000  |
| Gold      | 700 - 849   |
| Silver    | 550 - 699   |
| Bronze    | 400 - 549   |
| Subprime  | 200 - 399   |
| High-Risk | 0 - 199     |

---

## Features

- **Three-factor scoring** — repayment history, collateral discipline, and utilization ratio scored independently and combined.
- **Oracle access control** — the contract owner authorizes and revokes principals that may push data, keeping off-chain integrations flexible.
- **Incremental running averages** — collateral and utilization values are folded into a running mean on every update without requiring historical storage.
- **Score caching** — computed scores are persisted at the block height of the last update, making read queries O(1).
- **Neutral cold-start scores** — uninitialized borrowers start at 500 rather than 0, preventing false high-risk classifications for new participants.
- **Simulation endpoint** — integrators can compute a hypothetical score for arbitrary inputs without touching any state.
- **Threshold gate** — a single read-only call determines whether a borrower meets a minimum score, suitable for on-chain loan approval logic.
- **Batch updates** — collateral and utilization observations can be pushed atomically in a single transaction.

---

## Contract Architecture

### Data Structures

**`authorized-oracles`** `(map principal bool)`

Tracks which principals are permitted to push data updates. Managed exclusively by the contract owner.

---

**`borrower-records`** `(map principal { ... })`

Core credit data store. One entry per registered borrower.

| Field                  | Type | Description                                              |
|------------------------|------|----------------------------------------------------------|
| `total-loans`          | uint | Lifetime count of loans recorded                         |
| `on-time-repayments`   | uint | Loans repaid on or before the due date                   |
| `late-repayments`      | uint | Loans repaid after the due date                          |
| `defaults`             | uint | Loans that were defaulted                                |
| `avg-collateral-ratio` | uint | Running average collateral ratio in basis points         |
| `collateral-samples`   | uint | Number of collateral observations in the running average |
| `avg-utilization-ratio`| uint | Running average utilization ratio in basis points        |
| `utilization-samples`  | uint | Number of utilization observations in the running average|
| `registered-at`        | uint | Stacks block height at registration                      |
| `last-updated`         | uint | Stacks block height of most recent write                 |

---

**`credit-scores`** `(map principal { ... })`

Cached score breakdown. Refreshed automatically on every data update.

| Field              | Type | Description                                   |
|--------------------|------|-----------------------------------------------|
| `total-score`      | uint | Combined score (0 - 1000)                     |
| `repayment-score`  | uint | Repayment sub-score (0 - 450)                 |
| `collateral-score` | uint | Collateral sub-score (0 - 300)                |
| `utilization-score`| uint | Utilization sub-score (0 - 250)               |
| `computed-at`      | uint | Stacks block height when this score was cached|

### Error Codes

| Constant                    | Code  | Meaning                                              |
|-----------------------------|-------|------------------------------------------------------|
| `ERR-NOT-AUTHORIZED`        | u100  | Caller is not the contract owner                     |
| `ERR-ALREADY-REGISTERED`    | u101  | Borrower principal is already in the registry        |
| `ERR-NOT-REGISTERED`        | u102  | Borrower principal has not been registered           |
| `ERR-INVALID-PARAM`         | u103  | A parameter value is outside the accepted range      |
| `ERR-ORACLE-NOT-AUTHORIZED` | u104  | Caller is neither an authorized oracle nor the owner |
| `ERR-ZERO-DIVISION`         | u105  | Internal guard against divide-by-zero (not surfaced) |

---

## Public Functions

### Oracle Management

#### `add-oracle`

```
(add-oracle (oracle principal)) -> (response bool uint)
```

Grants a principal permission to push data updates. Only the contract owner may call this function.

| Parameter | Type      | Description                      |
|-----------|-----------|----------------------------------|
| `oracle`  | principal | The address to be authorized     |

Returns `(ok true)` on success. Returns `ERR-NOT-AUTHORIZED` if the caller is not the contract owner.

---

#### `remove-oracle`

```
(remove-oracle (oracle principal)) -> (response bool uint)
```

Revokes data-push permission from a principal. Only the contract owner may call this function.

| Parameter | Type      | Description                      |
|-----------|-----------|----------------------------------|
| `oracle`  | principal | The address to be de-authorized  |

Returns `(ok true)` on success. Returns `ERR-NOT-AUTHORIZED` if the caller is not the contract owner.

---

### Borrower Registration

#### `register-borrower`

```
(register-borrower (borrower principal)) -> (response bool uint)
```

Creates a new credit record for a borrower and initializes a neutral score of 500. Can be called by the borrower themselves, the contract owner, or any authorized oracle.

| Parameter  | Type      | Description                           |
|------------|-----------|---------------------------------------|
| `borrower` | principal | The address to register               |

Returns `(ok true)` on success. Returns `ERR-NOT-AUTHORIZED` if the caller has no permission to register on behalf of this address. Returns `ERR-ALREADY-REGISTERED` if the borrower has an existing record.

---

### Data Ingestion

All data ingestion functions are restricted to authorized oracles and the contract owner. Each function updates the borrower record and immediately refreshes the cached credit score, returning the new total score.

#### `record-repayment`

```
(record-repayment (borrower principal) (on-time bool)) -> (response uint uint)
```

Records a single repayment event. Increments `total-loans` and either `on-time-repayments` or `late-repayments` depending on the `on-time` flag.

| Parameter  | Type      | Description                                         |
|------------|-----------|-----------------------------------------------------|
| `borrower` | principal | The borrower whose record is being updated          |
| `on-time`  | bool      | `true` if repayment was made on or before due date  |

Returns `(ok new-total-score)` on success. Returns `ERR-ORACLE-NOT-AUTHORIZED` or `ERR-NOT-REGISTERED` on failure.

---

#### `record-default`

```
(record-default (borrower principal)) -> (response uint uint)
```

Records a default event. Increments both `total-loans` and `defaults`. This decreases the effective repayment rate and will reduce the repayment sub-score.

| Parameter  | Type      | Description                               |
|------------|-----------|-------------------------------------------|
| `borrower` | principal | The borrower who has defaulted            |

Returns `(ok new-total-score)` on success. Returns `ERR-ORACLE-NOT-AUTHORIZED` or `ERR-NOT-REGISTERED` on failure.

---

#### `update-collateral-ratio`

```
(update-collateral-ratio (borrower principal) (collateral-ratio-bp uint)) -> (response uint uint)
```

Adds a new collateral ratio observation to the borrower's running average. The value must be greater than zero.

| Parameter             | Type      | Description                                               |
|-----------------------|-----------|-----------------------------------------------------------|
| `borrower`            | principal | The borrower whose record is being updated                |
| `collateral-ratio-bp` | uint      | Current collateral ratio in basis points (e.g., `15000` = 150%) |

Returns `(ok new-total-score)` on success. Returns `ERR-INVALID-PARAM` if `collateral-ratio-bp` is zero.

---

#### `update-utilization-ratio`

```
(update-utilization-ratio (borrower principal) (utilization-bp uint)) -> (response uint uint)
```

Adds a new utilization ratio observation to the borrower's running average. The value must not exceed 10 000 bp (100%).

| Parameter        | Type      | Description                                                    |
|------------------|-----------|----------------------------------------------------------------|
| `borrower`       | principal | The borrower whose record is being updated                     |
| `utilization-bp` | uint      | Current utilization ratio in basis points (e.g., `3000` = 30%)|

Returns `(ok new-total-score)` on success. Returns `ERR-INVALID-PARAM` if `utilization-bp` exceeds `10000`.

---

#### `batch-update`

```
(batch-update (borrower principal) (collateral-ratio-bp uint) (utilization-bp uint)) -> (response uint uint)
```

Pushes both a collateral ratio and a utilization ratio observation in a single transaction, reducing oracle costs. Validation rules for each parameter are identical to their individual update functions.

| Parameter             | Type      | Description                                    |
|-----------------------|-----------|------------------------------------------------|
| `borrower`            | principal | The borrower whose record is being updated     |
| `collateral-ratio-bp` | uint      | Collateral ratio in basis points (must be > 0) |
| `utilization-bp`      | uint      | Utilization ratio in basis points (<= 10 000)  |

Returns `(ok new-total-score)` on success.

---

## Read-Only Functions

#### `get-credit-score`

```
(get-credit-score (borrower principal)) -> (response uint uint)
```

Returns the borrower's current total credit score (0 - 1000).

---

#### `get-score-breakdown`

```
(get-score-breakdown (borrower principal)) -> (response { total-score, repayment-score, collateral-score, utilization-score, computed-at } uint)
```

Returns the full cached score object, including each sub-component and the block height at which the score was last computed.

---

#### `get-borrower-record`

```
(get-borrower-record (borrower principal)) -> (response { ... } uint)
```

Returns the raw borrower data record containing all counters, running averages, sample counts, and metadata timestamps.

---

#### `get-credit-tier`

```
(get-credit-tier (borrower principal)) -> (response (string-ascii 10) uint)
```

Returns the human-readable credit tier string: `"Platinum"`, `"Gold"`, `"Silver"`, `"Bronze"`, `"Subprime"`, or `"High-Risk"`.

---

#### `get-repayment-rate-bp`

```
(get-repayment-rate-bp (borrower principal)) -> (response uint uint)
```

Returns the borrower's lifetime on-time repayment rate in basis points (0 - 10 000). Returns `0` if no loans have been recorded.

---

#### `meets-threshold`

```
(meets-threshold (borrower principal) (min-score uint)) -> (response bool uint)
```

Returns `(ok true)` if the borrower's total score is greater than or equal to `min-score`. Useful for on-chain loan approval checks.

| Parameter   | Type | Description                       |
|-------------|------|-----------------------------------|
| `min-score` | uint | Minimum acceptable score (0-1000) |

---

#### `simulate-score`

```
(simulate-score
  (total-loans uint)
  (on-time-repayments uint)
  (avg-collateral-ratio uint)
  (avg-utilization-ratio uint)
) -> (response { total-score, repayment-score, collateral-score, utilization-score } uint)
```

Computes a hypothetical credit score for the supplied parameters without reading from or writing to any state. Useful for pre-loan simulations and off-chain tooling.

| Parameter               | Type | Description                                         |
|-------------------------|------|-----------------------------------------------------|
| `total-loans`           | uint | Hypothetical lifetime loan count                    |
| `on-time-repayments`    | uint | Hypothetical on-time repayment count                |
| `avg-collateral-ratio`  | uint | Hypothetical average collateral ratio in basis points|
| `avg-utilization-ratio` | uint | Hypothetical average utilization ratio in basis points|

---

#### `is-oracle`

```
(is-oracle (who principal)) -> bool
```

Returns `true` if the given principal is currently an authorized oracle, `false` otherwise.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for integration tests)
- [Stacks CLI](https://docs.stacks.co/references/stacks-cli) (for deployment)

### Setup

1. Clone the repository.

```
git clone https://github.com/your-org/creditmesh
cd creditmesh
```

2. Install Clarinet if not already present.

```
brew install clarinet
```

Or download the binary directly from the [Clarinet releases page](https://github.com/hirosystems/clarinet/releases).

3. Initialize the project (if starting from the contract file alone).

```
clarinet new creditmesh
cd creditmesh
```

4. Place `creditmesh.clar` in the `contracts/` directory.

5. Register the contract in `Clarinet.toml`.

```toml
[contracts.creditmesh]
path = "contracts/creditmesh.clar"
clarity_version = 2
epoch = "2.5"
```

6. Verify the project is well-formed.

```
clarinet check
```

---

## Running Tests

Start the Clarinet console for interactive exploration.

```
clarinet console
```

Run the full test suite (Vitest or Clarinet test).

```
clarinet test
```

Example console session to verify basic scoring:

```
>> (contract-call? .creditmesh register-borrower tx-sender)
(ok true)

>> (contract-call? .creditmesh get-credit-score tx-sender)
(ok u500)

>> (contract-call? .creditmesh get-credit-tier tx-sender)
(ok "Subprime")

>> (contract-call? .creditmesh record-repayment tx-sender true)
(ok u725)

>> (contract-call? .creditmesh simulate-score u10 u10 u15000 u2000)
(ok { total-score: u1000, repayment-score: u450, collateral-score: u300, utilization-score: u250 })
```

---

## Deployment

### Testnet

1. Generate or import a Stacks account funded with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Add your deployer key to the environment.

```
export STACKS_PRIVATE_KEY=<your-testnet-private-key>
```

3. Deploy using the Stacks CLI.

```
stx deploy_contract creditmesh contracts/creditmesh.clar \
  --testnet \
  --privateKey $STACKS_PRIVATE_KEY \
  --fee 2000
```

4. Confirm the deployment on the [Hiro Explorer (testnet)](https://explorer.hiro.so/?chain=testnet) by searching for your deployer address.

5. Authorize at least one oracle immediately after deployment.

```
stx call_contract_func \
  <deployer-address>.creditmesh add-oracle \
  -a <oracle-address> \
  --testnet \
  --privateKey $STACKS_PRIVATE_KEY \
  --fee 500
```

### Mainnet

1. Ensure the contract has been audited and tested on testnet with representative data volumes.

2. Fund the deployer address with sufficient STX to cover the deployment fee (contract size determines cost).

3. Deploy to mainnet.

```
stx deploy_contract creditmesh contracts/creditmesh.clar \
  --mainnet \
  --privateKey $STACKS_PRIVATE_KEY \
  --fee 5000
```

4. Authorize oracle addresses immediately after deployment. The contract owner is the only privileged account once deployed; its key should be stored in a hardware wallet or multisig.

---

## Integration Guide

**Checking a borrower's score before issuing a loan:**

```clarity
(contract-call? .creditmesh meets-threshold borrower-principal u700)
```

Returns `(ok true)` if the borrower holds a Gold tier or above.

**Fetching the full breakdown for underwriting logic:**

```clarity
(contract-call? .creditmesh get-score-breakdown borrower-principal)
```

**Simulating the effect of a new repayment on an existing record:**

Fetch the current record first, then call `simulate-score` with incremented on-time count and total loans to project the post-repayment score before committing any update.

**Oracle data pipeline:**

Oracles should push data at natural event boundaries:

- Call `record-repayment` or `record-default` whenever a loan lifecycle event is finalized.
- Call `batch-update` on a regular heartbeat (e.g., each Stacks epoch) to keep collateral and utilization averages current.
- Avoid submitting duplicate observations for the same snapshot — each call to an update function permanently increments the sample count in the running average.

---

## Security Considerations

- **Oracle trust model**: The accuracy of CreditMesh scores depends entirely on the integrity of authorized oracles. Compromised oracles can inflate or deflate scores. Limit oracle authorization to well-audited, multi-sig-controlled accounts or dedicated oracle infrastructure.
- **No score deletion**: There is no function to delete or reset a borrower record. Negative history (defaults, low utilization) persists in the running average indefinitely. Integrators should account for this when interpreting scores for borrowers with very old negative data.
- **Integer truncation**: All arithmetic uses Clarity's unsigned integer division, which truncates toward zero. Scores at exact threshold boundaries behave deterministically as specified in the scoring tables.
- **Owner key management**: The `CONTRACT-OWNER` is set to `tx-sender` at deployment and cannot be changed. Protect the deployer private key with hardware security; losing it means losing the ability to manage oracles.
- **Utilization cap**: `update-utilization-ratio` rejects any value above 10 000 bp. Sending `u10001` or higher returns `ERR-INVALID-PARAM`, preventing corrupted averages from a misbehaving oracle.

---

## License

This project is released under the MIT License. See `LICENSE` for full terms.