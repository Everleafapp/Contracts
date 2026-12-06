# Deploying

Section 3 (funded stack, left off) has been run on 10 chains: see `deployments/<chainId>.json`. Sections 1 and 2
(LEAF mirrors and pools) have not been run on any live network yet. Every command was rehearsed on an anvil fork first
(`script/rehearse.sh base|bsc`, which writes `deployments/rehearsal/`, not committed). Keys are read from the environment or a
hardware wallet at run time; never paste a key into a file in this repo.

Order: (1) LEAF exists on Solana → (2) Solana hub (MIRRORS.md) → (3) spokes → (4) register peers both ways →
(5) bridge LEAF to each spoke → (6) seed pools → (7) funded stack (any time; stays off).

## 0. Once

```bash
script/build-ntt.sh
forge build && forge test
```

## 1. Spoke on an EVM chain (LeafMirror + NTT manager + transceiver)

```bash
export WORMHOLE_CORE=0xbebdb6C8ddC678FfA9f8748f85C815C556Dd8ac6   # Base; see MIRRORS.md for every chain
export OUTBOUND_LIMIT_LEAF=1000000 INBOUND_LIMIT_LEAF=2000000
export OWNER=<treasury multisig>
export HUB_MANAGER=<Solana NTT program id as bytes32> HUB_TRANSCEIVER=<its emitter PDA as bytes32>   # or leave unset and use RegisterHub later
forge script script/DeploySpoke.s.sol --rpc-url base --broadcast --ledger --sender <DEPLOYER> --slow
```

The script predicts the manager proxy's address from the deployer's nonce, deploys LeafMirror with that address as
its only minter, then the manager and transceiver, and stops with `PredictionMismatch` if anything sent a
transaction from the deployer in between. Use a fresh deployer address per chain.

Later peer registration or limit changes (owner):

```bash
MANAGER=<spoke manager> TRANSCEIVER=<spoke transceiver> HUB_MANAGER=... HUB_TRANSCEIVER=... INBOUND_LIMIT_LEAF=2000000 \
forge script script/RegisterHub.s.sol --rpc-url base --broadcast --ledger --sender <OWNER>
```

## 2. Seed pools (treasury)

Price input: what 1 LEAF costs in the quote coin on pump.fun at that moment, times 1e18
(e.g. 0.000002 ETH → `LEAF_PRICE_E18=2000000000000`). The script refuses to add liquidity if the pool already exists
at a different price (`MAX_TICK_DRIFT`).

```bash
# Uniswap v4 (Base shown; POSITION_MANAGER per chain from Uniswap's deployments page)
POSITION_MANAGER=0x7C5f5A4bBd8fD63184577525326123B519429bDc LEAF=<mirror> QUOTE=0x0000000000000000000000000000000000000000 \
LEAF_PRICE_E18=<price> LEAF_AMOUNT=<wei> QUOTE_AMOUNT=<wei> LOCKER=<LeafLpLocker> \
forge script script/SeedPoolV4.s.sol --rpc-url base --broadcast --ledger --sender <TREASURY>

# LEAF/USDC instead: QUOTE=<USDC> QUOTE_DECIMALS=6 (approves Permit2 for both tokens)

# PancakeSwap Infinity CL (BNB Chain)
LEAF=<mirror> LEAF_PRICE_E18=<price in BNB> LEAF_AMOUNT=<wei> QUOTE_AMOUNT=<wei> LOCKER=<LeafLpLocker> \
forge script script/SeedPoolInfinity.s.sol --rpc-url bsc --broadcast --ledger --sender <TREASURY>
```

## 3. Funded stack (stays off)

```bash
ADMIN=<multisig> TREASURY=<treasury vault> ATTESTER=<attester address> BASE=0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c \
STAKE_TOKEN=<stand-in until LEAF> DEX=infinity CL_POOL_MANAGER=0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b \
VAULT=0x238a358808379702088667322f80aC48bAd5e6c4 WRAPPED_NATIVE=0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c \
forge script script/DeployFunded.s.sol --rpc-url bsc --broadcast --ledger --sender <DEPLOYER>
```

Then the admin: `acceptOwnership()` on LeafStakePool, LeafChallengeRegistry and the factory; `setTier`; `setFeed` on both
oracles (stake: 7-day window; trading: e.g. 30 min) and start a keeper poking them; `setCaps(5_000e18-ish, 50_000e18-ish
in base units)`; `setKeeper`; the treasury approves the factory up to the total cap. `setFundedLive(true)` only after
the legal check and an audit. On LEAF launch day: `LeafStakePool.setStakeToken(LEAF, true)` (only while the pool is empty).

## 4. Costs (gas measured in the fork rehearsals; gas prices read 2026-12-05)

| Step | Gas |
|---|---|
| Spoke (library, token, manager, transceiver, wiring) | ≈ 10.6 M |
| Seed one pool (init, approvals, mint) | ≈ 0.5 M (v4) / 0.7 M (Infinity) |
| Funded stack + locker | ≈ 13.9 M |

| Chain | Gas price | Spoke + one pool | + funded stack |
|---|---|---|---|
| Base | 0.010 gwei | ≈ 0.0001 ETH + L1 data fee (well under 0.002 ETH) | - |
| Arbitrum | 0.021 gwei | ≈ 0.0003 ETH + L1 component | - |
| BNB Chain | 0.05 gwei | ≈ 0.0006 BNB | ≈ 0.0012 BNB total |
| Avalanche | 7.5 nAVAX | ≈ 0.085 AVAX | - |
| Ethereum | 11.9 gwei | ≈ 0.13 ETH (varies a lot) | - |
| Solana hub | - | ≈ 8.7 SOL in the wallet, ≈ 4.33 SOL stays locked as program rent (MIRRORS.md §2) | - |

Not included: the LEAF and native coin that go into the pools (the owner's choice), Wormhole relaying fees if
automatic relaying is used, keeper gas for oracle pokes.
