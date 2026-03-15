# YieldPrint

YieldPrint is a Stacks smart contract that profiles DeFi interaction patterns, protocol-hopping behavior, and composability risk for any Stacks address. It provides an on-chain risk engine that scores addresses across five weighted dimensions, maintains a full interaction ledger, tracks sequential protocol switches, and stores point-in-time snapshots of yield profiles.

---

## Table of Contents

- [Overview](#overview)
- [Architecture](#architecture)
- [Risk Scoring Model](#risk-scoring-model)
- [Contract Functions](#contract-functions)
  - [Admin Functions](#admin-functions)
  - [Interaction Recording](#interaction-recording)
  - [Snapshot Functions](#snapshot-functions)
  - [Read-Only: Protocol Queries](#read-only-protocol-queries)
  - [Read-Only: Profile Queries](#read-only-profile-queries)
  - [Read-Only: Hop Queries](#read-only-hop-queries)
  - [Read-Only: Snapshot Queries](#read-only-snapshot-queries)
  - [Read-Only: Risk Analysis](#read-only-risk-analysis)
  - [Read-Only: Global Stats](#read-only-global-stats)
- [Error Codes](#error-codes)
- [Action Types](#action-types)
- [Constants Reference](#constants-reference)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Examples](#usage-examples)

---

## Overview

YieldPrint tracks how addresses move across DeFi protocols on Stacks. Every time a user deposits, borrows, swaps, stakes, or performs any supported DeFi action, the contract updates that address's interaction ledger and recalculates a composability risk score between 0 and 1000. Scores are bucketed into four risk tiers: low, medium, high, and critical.

The contract is designed to be used by:

- DeFi protocols that want to gate features or adjust parameters based on user risk profiles
- Analysts and indexers that need structured, on-chain DeFi behavior data
- Risk dashboards that surface protocol-hopping and leverage behavior in real time

---

## Architecture

The contract is organized into five logical subsystems.

**Protocol Registry**
An admin-managed list of known DeFi protocols. Each protocol has a name, category, admin-assigned base risk score, and an active/inactive flag. Up to 100 protocols can be registered. A reverse name index provides lookup by protocol name.

**Interaction Ledger**
A per-address, per-protocol activity log that accumulates deposited, withdrawn, borrowed, repaid, swapped, staked, and claimed volume. Each entry also tracks interaction count, first-seen block, last-seen block, and whether the address currently holds an active position in that protocol.

**Risk Engine**
An on-chain scoring function that computes a composability risk score from 0 to 1000 using five weighted components. The score is recalculated automatically on every recorded interaction and can be triggered on-demand.

**Snapshot Store**
Point-in-time captures of an address's full yield profile, keyed by a sequential snapshot ID. Anyone can take a snapshot for any address that has a profile. Each snapshot records who triggered it and at which block.

**Hop Tracker**
A circular buffer (up to 50 entries per address) that records each sequential protocol switch. A hop is detected whenever an address interacts with a different protocol than it touched last. The buffer uses a slot-modulo scheme so that old hops are overwritten in order.

---

## Risk Scoring Model

The composability risk score is computed as a weighted sum of five normalized components. Each component normalizes a raw metric to a 0-1000 scale before applying its weight. The final score is clamped to 1000.

| Component | Weight | Raw Metric | Saturation Point |
|---|---|---|---|
| Protocol count | 200 | Distinct protocols used | 20 protocols |
| Hop frequency | 250 | Recent protocol switches | 10 recent hops |
| Borrow ratio | 200 | Interaction count * 500 / (volume + 1) | 1000 |
| Action diversity | 150 | Total interaction count | 200 interactions |
| Recency | 200 | Activity within last 144 blocks (~24 hrs) | Full decay past window |

**Risk Tiers**

| Tier | Score Range |
|---|---|
| low | 0 - 250 |
| medium | 251 - 500 |
| high | 501 - 750 |
| critical | 751 - 1000 |

The recency component awards full weight when the address has been active within the last 144 blocks and decays linearly to zero as inactivity extends beyond that window.

---

## Contract Functions

### Admin Functions

#### `set-paused`

```
(set-paused (paused bool))
```

Pauses or unpauses the contract. When paused, all state-mutating functions revert with `ERR-PAUSED`. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| paused | bool | true to pause, false to unpause |

Returns `(ok bool)`.

---

#### `add-operator`

```
(add-operator (operator principal))
```

Adds a principal to the operator whitelist. Operators are permitted to record interactions on behalf of other addresses. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| operator | principal | Address to grant operator status |

Returns `(ok true)`.

---

#### `remove-operator`

```
(remove-operator (operator principal))
```

Deactivates an operator. The operator entry is retained in the map but marked inactive. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| operator | principal | Address to revoke operator status from |

Returns `(ok true)`.

---

#### `register-protocol`

```
(register-protocol (name (string-ascii 64)) (category (string-ascii 32)) (risk-base uint))
```

Registers a new DeFi protocol in the registry and assigns it a sequential protocol ID starting at 1. A protocol name must be unique. The registry cap is 100 protocols. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| name | string-ascii 64 | Unique human-readable protocol name |
| category | string-ascii 32 | Protocol category: lending, dex, yield, bridge, staking, etc. |
| risk-base | uint | Admin-assigned base risk score from 0 to 100 |

Returns `(ok uint)` where the uint is the newly assigned protocol ID.

---

#### `set-protocol-active`

```
(set-protocol-active (protocol-id uint) (active bool))
```

Activates or deactivates a registered protocol. Interactions against an inactive protocol will be rejected. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| protocol-id | uint | ID of the protocol to update |
| active | bool | true to activate, false to deactivate |

Returns `(ok true)`.

---

#### `update-protocol-risk`

```
(update-protocol-risk (protocol-id uint) (risk-base uint))
```

Updates the admin-assigned base risk score of a registered protocol. Only the contract owner can call this function.

| Parameter | Type | Description |
|---|---|---|
| protocol-id | uint | ID of the protocol to update |
| risk-base | uint | New base risk score from 0 to 100 |

Returns `(ok true)`.

---

### Interaction Recording

#### `record-interaction`

```
(record-interaction (address principal) (protocol-id uint) (action uint) (amount uint))
```

Records a DeFi interaction for an address against a registered, active protocol. This is the primary write function of the contract. It performs the following steps in sequence:

1. Validates inputs (action type, amount greater than zero, protocol exists and is active)
2. Creates a blank profile for the address if this is its first interaction
3. Updates per-protocol stats (deposited, withdrawn, borrowed, repaid, swapped, staked, claimed volumes and interaction count)
4. Detects a protocol hop if the address last interacted with a different protocol and writes the hop to the circular buffer
5. Refreshes the aggregate profile counters and recalculates the composability risk score and tier
6. Emits an `interaction-recorded` print event

Callable by the address itself, the contract owner, or any active operator.

| Parameter | Type | Description |
|---|---|---|
| address | principal | Address whose interaction is being recorded |
| protocol-id | uint | ID of the protocol being interacted with |
| action | uint | Action type constant (1-10, see Action Types) |
| amount | uint | Token amount involved in the interaction (must be greater than 0) |

Returns `(ok true)`.

---

### Snapshot Functions

#### `take-snapshot`

```
(take-snapshot (address principal))
```

Captures a point-in-time snapshot of an address's current yield profile and stores it under a sequential snapshot ID. The address must already have a profile (at least one recorded interaction). Updates the address's latest-snapshot pointer. Emits a `snapshot-taken` print event. Callable by anyone.

| Parameter | Type | Description |
|---|---|---|
| address | principal | Address to snapshot |

Returns `(ok uint)` where the uint is the assigned snapshot ID.

---

#### `refresh-score`

```
(refresh-score (address principal))
```

Triggers an on-demand recalculation of the composability risk score for an address using the current on-chain state. Updates the score, tier, and last-scored-block in the profile. Callable by anyone.

| Parameter | Type | Description |
|---|---|---|
| address | principal | Address whose score should be refreshed |

Returns `(ok uint)` where the uint is the newly computed score.

---

#### `reset-recent-hops`

```
(reset-recent-hops (address principal))
```

Resets the recent-hops counter on an address's profile to zero. This affects the hop-frequency component of the risk score on the next calculation. Callable by the address itself, the contract owner, or any active operator.

| Parameter | Type | Description |
|---|---|---|
| address | principal | Address whose recent-hops counter should be reset |

Returns `(ok true)`.

---

### Read-Only: Protocol Queries

#### `get-protocol`

```
(get-protocol (protocol-id uint))
```

Returns the full protocol record for the given ID, or `none` if not found.

---

#### `get-protocol-by-name`

```
(get-protocol-by-name (name (string-ascii 64)))
```

Looks up a protocol by its unique name using the reverse index and returns the full protocol record, or `none` if not found.

---

#### `get-protocol-count`

```
(get-protocol-count)
```

Returns the total number of registered protocols as a `uint`.

---

### Read-Only: Profile Queries

#### `get-profile`

```
(get-profile (address principal))
```

Returns the full address profile map entry, or `none` if the address has no recorded interactions.

Fields returned: `protocols-used`, `total-interactions`, `total-volume`, `total-hops`, `recent-hops`, `composability-score`, `risk-tier`, `first-activity`, `last-activity`, `last-scored-block`.

---

#### `get-composability-score`

```
(get-composability-score (address principal))
```

Returns `(ok uint)` with the current composability score (0-1000), or `ERR-NO-PROFILE` if the address has no profile.

---

#### `get-risk-tier`

```
(get-risk-tier (address principal))
```

Returns `(ok (string-ascii 8))` with the current risk tier label (`"low"`, `"medium"`, `"high"`, or `"critical"`), or `ERR-NO-PROFILE`.

---

#### `get-address-protocol-stats`

```
(get-address-protocol-stats (address principal) (protocol-id uint))
```

Returns the per-protocol interaction summary for an address and protocol pair, or `none` if no interactions have been recorded for that pair.

Fields returned: `total-deposited`, `total-withdrawn`, `total-borrowed`, `total-repaid`, `total-swapped`, `total-staked`, `total-claimed`, `interaction-count`, `first-seen`, `last-seen`, `active-position`.

---

### Read-Only: Hop Queries

#### `get-hop-cursor`

```
(get-hop-cursor (address principal))
```

Returns the hop cursor for an address containing `latest-hop-id` (the global hop ID of the most recent hop) and `hop-count` (total lifetime hops recorded for this address), or `none`.

---

#### `get-hop-by-slot`

```
(get-hop-by-slot (address principal) (slot uint))
```

Returns the hop record stored in the given slot of the address's circular buffer (slots 0 through 49), or `none`. Useful for iterating recent hops.

---

#### `get-hop`

```
(get-hop (hop-id uint))
```

Returns the global hop record for the given hop ID, or `none`. Each record contains `address`, `from-protocol`, `to-protocol`, `block-height`, and `action`.

---

### Read-Only: Snapshot Queries

#### `get-snapshot`

```
(get-snapshot (snapshot-id uint))
```

Returns the snapshot record for the given ID, or `none`. Each snapshot records the full profile state at the time it was taken, along with `taken-at` block height and `taken-by` principal.

---

#### `get-latest-snapshot`

```
(get-latest-snapshot (address principal))
```

Returns the most recent snapshot taken for an address, or `none` if no snapshot has been taken.

---

#### `get-total-snapshots`

```
(get-total-snapshots)
```

Returns the total number of snapshots taken across all addresses as a `uint`.

---

### Read-Only: Risk Analysis

#### `get-risk-breakdown`

```
(get-risk-breakdown (address principal))
```

Returns a detailed risk summary for an address as `(some {...})`, or `none` if no profile exists.

Fields returned: `address`, `composability-score`, `risk-tier`, `protocols-used`, `total-interactions`, `total-volume`, `total-hops`, `recent-hops`, `first-activity`, `last-activity`, `blocks-since-active`, `last-scored-block`.

---

#### `compare-risk`

```
(compare-risk (addr-a principal) (addr-b principal))
```

Returns a side-by-side risk comparison of two addresses. Addresses with no profile are treated as having a score of 0.

Fields returned: `addr-a`, `score-a`, `addr-b`, `score-b`, `higher-risk` (the address with the higher score), `score-delta` (absolute difference between the two scores).

---

#### `exceeds-risk-threshold`

```
(exceeds-risk-threshold (address principal) (threshold uint))
```

Returns `true` if the address's composability score is strictly greater than the given threshold, `false` otherwise (including when no profile exists). Useful for on-chain gating logic in other contracts.

| Parameter | Type | Description |
|---|---|---|
| address | principal | Address to check |
| threshold | uint | Score threshold to compare against (0-1000) |

---

#### `is-active-operator`

```
(is-active-operator (operator principal))
```

Returns `true` if the given principal is a currently active operator, `false` otherwise.

---

### Read-Only: Global Stats

#### `get-global-stats`

```
(get-global-stats)
```

Returns a summary of contract-wide state.

Fields returned: `protocol-count`, `total-interactions-recorded`, `total-snapshots-taken`, `contract-paused`, `current-block`.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u1000 | ERR-NOT-OWNER | Caller is not the contract owner |
| u1001 | ERR-PROTOCOL-EXISTS | A protocol with that name is already registered |
| u1002 | ERR-PROTOCOL-NOT-FOUND | No protocol found with that ID, or it is inactive |
| u1003 | ERR-INVALID-AMOUNT | Amount must be greater than zero |
| u1004 | ERR-INVALID-ACTION | Action type is not a recognized constant |
| u1005 | ERR-ALREADY-RECORDED | Reserved for duplicate-detection use |
| u1006 | ERR-NOT-AUTHORIZED | Caller is not the target address, an operator, or the owner |
| u1007 | ERR-SNAPSHOT-NOT-FOUND | No snapshot exists for the given ID |
| u1008 | ERR-MAX-PROTOCOLS | The 100-protocol registry cap has been reached |
| u1009 | ERR-PAUSED | The contract is currently paused |
| u1010 | ERR-INVALID-RISK-TIER | Risk base score exceeds 100 |
| u1011 | ERR-NO-PROFILE | No profile exists for the given address |

---

## Action Types

| Constant | Value | Description |
|---|---|---|
| ACTION-DEPOSIT | 1 | Depositing assets into a protocol |
| ACTION-WITHDRAW | 2 | Withdrawing assets from a protocol |
| ACTION-BORROW | 3 | Borrowing assets from a lending protocol |
| ACTION-REPAY | 4 | Repaying a borrow position |
| ACTION-SWAP | 5 | Exchanging tokens on a DEX |
| ACTION-STAKE | 6 | Staking tokens in a protocol |
| ACTION-UNSTAKE | 7 | Withdrawing staked tokens |
| ACTION-CLAIM | 8 | Claiming rewards or yield |
| ACTION-PROVIDE-LP | 9 | Adding liquidity to a liquidity pool |
| ACTION-REMOVE-LP | 10 | Removing liquidity from a pool |

Actions 1, 3, 6, and 9 (DEPOSIT, BORROW, STAKE, PROVIDE-LP) set the `active-position` flag to true on the per-protocol stats entry.

---

## Constants Reference

| Constant | Value | Description |
|---|---|---|
| MAX-PROTOCOLS | 100 | Maximum number of registered protocols |
| MAX-HOPS-TRACKED | 50 | Circular buffer size for per-address hops |
| HOP-WINDOW-BLOCKS | 144 | Blocks (~24 hours) used for recency scoring |
| RISK-LOW-MAX | 250 | Upper bound of the low risk tier |
| RISK-MEDIUM-MAX | 500 | Upper bound of the medium risk tier |
| RISK-HIGH-MAX | 750 | Upper bound of the high risk tier |
| WEIGHT-PROTOCOL-COUNT | 200 | Scoring weight for protocol diversity |
| WEIGHT-HOP-FREQUENCY | 250 | Scoring weight for recent hops |
| WEIGHT-BORROW-RATIO | 200 | Scoring weight for leverage proxy |
| WEIGHT-ACTION-DIVERSITY | 150 | Scoring weight for interaction breadth |
| WEIGHT-RECENCY | 200 | Scoring weight for recent activity |

---

## Installation

YieldPrint is developed and tested with [Clarinet](https://github.com/hirosystems/clarinet), the Stacks smart contract development toolkit.

**Prerequisites**

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for Clarinet JS SDK tests)
- A Stacks wallet with STX for deployment costs

**Install Clarinet**

Using Homebrew on macOS:

```
brew install clarinet
```

Using the installer script on Linux:

```
curl -L https://github.com/hirosystems/clarinet/releases/latest/download/clarinet-linux-x64.tar.gz | tar xz
mv clarinet /usr/local/bin/
```

Verify the installation:

```
clarinet --version
```

**Clone and Initialize the Project**

```
git clone <repository-url>
cd yieldprint
```

If you are integrating the contract into an existing Clarinet project, copy `contracts/yieldprint.clar` into your project's `contracts/` directory and add an entry to `Clarinet.toml`:

```toml
[contracts.yieldprint]
path = "contracts/yieldprint.clar"
clarity_version = 2
epoch = "2.5"
```

**Check the Contract**

```
clarinet check
```

**Run the Test Suite**

```
clarinet test
```

---

## Deployment

**Local Devnet**

Start a local Stacks devnet with a pre-funded deployer account:

```
clarinet devnet start
```

Deploy all contracts defined in `Clarinet.toml`:

```
clarinet deploy --devnet
```

**Testnet**

Create a `.env` file with your deployer credentials:

```
STACKS_NETWORK=testnet
DEPLOYER_MNEMONIC="your twelve word mnemonic phrase here"
```

Deploy to the Stacks testnet:

```
clarinet deploy --testnet
```

Clarinet will broadcast the deploy transaction and print the resulting contract identifier in the form `ST1DEPLOYER.yieldprint`.

**Mainnet**

Review and audit the contract thoroughly before deploying to mainnet. When ready:

```
clarinet deploy --mainnet
```

Confirm the transaction cost estimate shown before signing.

**Post-Deployment Setup**

After deployment, the contract owner (the deployer address) must register at least one protocol before interactions can be recorded. Use the Stacks CLI or the Hiro Web Wallet to call:

```
register-protocol "alex-dex" "dex" u40
register-protocol "arkadiko" "lending" u60
register-protocol "bitflow" "dex" u35
```

Optionally add operator addresses that are authorized to record interactions on behalf of users:

```
add-operator 'ST2OPERATOR_ADDRESS_HERE'
```

---

## Usage Examples

The following examples use the Stacks CLI (`stx`) syntax for illustration. Any Stacks transaction-signing tool or SDK can be used equivalently.

**Record a deposit interaction**

A user calls this directly for their own address:

```
contract-call yieldprint record-interaction
  tx-sender
  u1
  u1
  u1000000
```

This records a deposit of 1,000,000 micro-units into protocol ID 1 for the caller's own address.

**Query a composability score**

```
contract-call? yieldprint get-composability-score 'ST1USER_ADDRESS_HERE'
```

**Take a profile snapshot**

```
contract-call yieldprint take-snapshot 'ST1USER_ADDRESS_HERE'
```

**Compare two addresses**

```
contract-call? yieldprint compare-risk
  'ST1USER_A_ADDRESS_HERE'
  'ST1USER_B_ADDRESS_HERE'
```

**Gate access in another contract using risk score**

```clarity
(define-public (protected-action)
  (begin
    (asserts!
      (not (contract-call? .yieldprint exceeds-risk-threshold tx-sender u750))
      (err u403)
    )
    ;; ... action logic
    (ok true)
  )
)
```