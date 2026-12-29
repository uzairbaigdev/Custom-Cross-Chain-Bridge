# Custom Cross-Chain Bridge · Lock-and-Mint

A clean, dependency-free **Foundry + Solidity** implementation of a custom
cross-chain bridge using the **lock-and-mint / burn-and-release** model: lock
tokens on the source chain, mint wrapped tokens on the destination chain, and
burn the wrapped tokens to release the originals on the way back.

> **Saylani Bootcamp — Assignment #21 · Custom Cross-Chain Bridge**
> Assigned 12/10/2026 · Author: [Uzair Baig](https://github.com/uzairbaigdev)

## How it works

The same two contracts are deployed on **both** chains:

- **`BridgeToken` (BRT)** — the ERC-20 being bridged. On the source chain it
  is the native token; on the destination chain it is the wrapped
  representation. Only the bridge may mint or burn it.
- **`CustomCrossChainBridge`** — locks/releases native BRT on the source
  chain and mints/burns wrapped BRT on the destination chain.

An off-chain **validator (relayer)** watches bridge events on one chain and
submits the matching transaction on the other.

### Chain A → Chain B (lock and mint)

```text
User                Bridge A              Validator             Bridge B
  |  approve + lock     |                      |                     |
  | ------------------> |  TokensLocked event  |                     |
  |   BRT moves into    | -------------------> |  mint(depositId)    |
  |   bridge A          |                      | ------------------> |
  |                     |                      |   wrapped BRT       |
  |                     |                      |   minted to user    |
```

1. The user approves bridge A and calls `lock(amount, recipient, destinationChainId)`.
   The BRT moves into the bridge and a `TokensLocked` event is emitted with a
   unique `depositId`.
2. The validator sees the event and calls `mint(depositId, recipient, amount)`
   on bridge B, which mints the same amount of wrapped BRT.
3. Each `depositId` can be minted **at most once** — replaying it reverts.

### Chain B → Chain A (burn and release)

```text
User                Bridge B              Validator             Bridge A
  |  burn               |                      |                     |
  | ------------------> |  TokensBurned event  |                     |
  |   wrapped BRT       | -------------------> |  release(burnId)    |
  |   destroyed         |                      | ------------------> |
  |                     |                      |   locked BRT sent   |
  |                     |                      |   back to user      |
```

1. The user calls `burn(amount, recipient, destinationChainId)` on bridge B.
   The wrapped BRT is destroyed and a `TokensBurned` event is emitted with a
   unique `burnId`.
2. The validator calls `release(burnId, recipient, amount)` on bridge A,
   which sends the originally locked BRT to the recipient.
3. Each `burnId` can be released **at most once**, and the bridge can never
   release more BRT than it actually holds.

At all times the intended invariant is:

```text
wrapped BRT total supply on chain B  ==  BRT locked in bridge A
```

### Unique transfer ids

Every lock and burn gets a deterministic, unique id that the relayer carries
across chains:

```solidity
depositId = keccak256(abi.encode("LOCK", sourceChainId, sender, recipient, amount, nonce));
burnId    = keccak256(abi.encode("BURN", sourceChainId, sender, recipient, amount, nonce));
```

`nonce` is a per-bridge counter that increments on every lock/burn, so even
the same user bridging the same amount twice produces two different ids. The
`"LOCK"` / `"BURN"` tag keeps the two id namespaces separate. The
`computeDepositId` / `computeBurnId` helpers are public so a relayer can
recompute and verify ids off-chain.

## Trust model — read this

This bridge is **validator-trusted**, and that is its biggest weakness:

- The validator alone decides which locks and burns are real. The contracts
  cannot verify events from the other chain.
- A **compromised or dishonest validator key** can call `mint` with invented
  deposit ids to create unbacked wrapped BRT, or call `release` with invented
  burn ids to drain every token locked in the bridge.
- A validator that goes **offline** halts the bridge: locks and burns still
  work, but nothing is minted or released until it returns. User funds are
  not lost, just stuck.
- The **owner** can replace the validator and pause the bridge, so the owner
  key is equally sensitive.

Production bridges mitigate this with light-client / state proofs (trustless
verification), optimistic fraud-proof windows, or a threshold signature scheme
across many independent validators, so no single key can steal funds. This
project intentionally keeps the simple single-validator model to demonstrate
the core lock-and-mint mechanics clearly.

> ⚠️ Educational implementation for a bootcamp assignment. It has not been
> audited — do not use it to custody real funds.

## Features

- ✅ Lock-and-mint (A → B) and burn-and-release (B → A) in one bridge contract
- ✅ Replay protection: `processedDeposits` / `processedBurns`, marked before
  tokens move
- ✅ Deterministic unique ids bound to chain, sender, recipient, amount, nonce
- ✅ Validator-only `mint` / `release`; owner-only validator rotation and pause
- ✅ Emergency `pause` / `unpause` covering lock, mint, burn, and release
- ✅ Release capped by the bridge's actual locked balance
- ✅ Token `mint` / `burn` restricted to the bridge contract only
- ✅ Custom errors, complete NatSpec documentation, zero external dependencies
- ✅ 21 Foundry tests simulating both chains, including full round trips

## Project structure

```text
Custom-Cross-Chain-Bridge/
├── src/
│   ├── BridgeToken.sol               # BRT ERC-20, bridge-only mint/burn
│   └── CustomCrossChainBridge.sol    # Lock/mint/burn/release bridge
├── test/
│   └── CustomCrossChainBridge.t.sol  # 21 Foundry tests (two-chain simulation)
├── script/
│   └── DeployCustomCrossChainBridge.s.sol
├── foundry.toml
└── README.md
```

## Contract functions

| Function | Who calls it | Purpose |
| --- | --- | --- |
| `lock(amount, recipient, destinationChainId)` | User (source chain) | Lock native BRT, emit `TokensLocked` with a `depositId` |
| `mint(depositId, recipient, amount)` | Validator (destination chain) | Mint wrapped BRT for a verified lock |
| `burn(amount, recipient, destinationChainId)` | User (destination chain) | Burn wrapped BRT, emit `TokensBurned` with a `burnId` |
| `release(burnId, recipient, amount)` | Validator (source chain) | Release locked BRT for a verified burn |
| `computeDepositId(...)` / `computeBurnId(...)` | Anyone (view) | Recompute transfer ids off-chain |
| `setValidator(address)` | Owner | Rotate the relayer key |
| `pause()` / `unpause()` | Owner | Emergency stop / resume |
| `token.setBridge(address)` | Token owner | Authorize the bridge to mint/burn BRT |

## Security notes

- **Replay:** ids are marked processed before minting/releasing, and the
  monotonic nonce makes every lock/burn id unique.
- **Backing:** wrapped tokens are minted only by the bridge, only through
  `mint`; the token owner cannot mint directly. Deploy the destination token
  with **zero initial supply** so every wrapped token is backed by a lock.
- **Destination checks:** zero amounts, zero recipients, and a destination
  chain id of `0` or the current chain all revert.
- **Pause:** pausing blocks all four bridge operations but preserves state;
  already-processed ids stay processed after unpausing.
- **Failed operations** revert the whole call, so a failed lock/burn does not
  consume a nonce or leave a half-processed id behind.

## Quick start

### Prerequisites

- [Foundry](https://book.getfoundry.sh/getting-started/installation)

### Build and test

```bash
git clone https://github.com/uzairbaigdev/Custom-Cross-Chain-Bridge.git
cd Custom-Cross-Chain-Bridge
forge build
forge test -vvv
```

Expected result: **21 tests passed, 0 failed.** The tests simulate both
chains with two token+bridge pairs in one EVM and relay ids between them
exactly as the off-chain validator would.

### Deploy

Run the deploy script **once on each chain**. It deploys the token and
bridge and wires `token.setBridge(bridge)` for you.

Source chain (native BRT — give it a real supply):

```bash
VALIDATOR=0xYourRelayerAddress INITIAL_SUPPLY=1000000000000000000000000 \
forge script script/DeployCustomCrossChainBridge.s.sol:DeployCustomCrossChainBridge \
  --rpc-url <SOURCE_RPC_URL> --private-key $PRIVATE_KEY --broadcast
```

Destination chain (wrapped BRT — **zero** supply):

```bash
VALIDATOR=0xYourRelayerAddress INITIAL_SUPPLY=0 \
forge script script/DeployCustomCrossChainBridge.s.sol:DeployCustomCrossChainBridge \
  --rpc-url <DESTINATION_RPC_URL> --private-key $PRIVATE_KEY --broadcast
```

Then run a relayer that:

1. Watches `TokensLocked` on the source bridge → calls `mint` on the
   destination bridge with the event's `depositId`, `recipient`, `amount`.
2. Watches `TokensBurned` on the destination bridge → calls `release` on the
   source bridge with the event's `burnId`, `recipient`, `amount`.
3. Waits for enough block confirmations on the origin chain before relaying,
   so a chain reorganization cannot create unbacked mints.

## Tech stack

- **Solidity** 0.8.26
- **Foundry** (Forge build/test, deploy scripts)
- **ERC-20** token standard, lock-and-mint bridge pattern

## License

[MIT](./LICENSE)
