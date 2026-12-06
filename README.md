# Everleaf contracts

The on-chain side of Everleaf: three sets of Solidity contracts, each its own Foundry project, all deployed and
verified on Sourcify. **Beta. None of it is audited.** Read [SECURITY.md](SECURITY.md) before trusting any of it with
money.

| Folder | What it is | Deployed |
| --- | --- | --- |
| [`launch/`](launch/) | The launchpad: 16 launch types on Uniswap v4 hooks and PancakeSwap Infinity CL hooks | 11 chains |
| [`vault/`](vault/) | Leaf Vault: a smart-contract wallet signed only by hash-based one-time keys (WOTS+ under a Merkle tree) | 12 chains |
| [`funded/`](funded/) | Funded Agents (stake, challenges, funded trading accounts under on-chain limits), TWAP oracles, swap adapters, LP locker, LEAF mirror | 10 chains, switched off |
| [`deployments/`](deployments/) | Every address per chain, the README table generator and the Sourcify checker | |

## What each set does

### Launch

Every launch deploys a token and opens its pool in one transaction. The whole supply sits in two locked positions shaped
like a bonding curve (800M tokens from the launch price to the graduation price, 200M above it); nothing can remove the
liquidity, and graduation is a price level, not a migration. The pool trades on any route of its DEX from the first
block. The hook takes the tax on the quote leg and books it in the fee vault.

The sixteen launch types decide where a coin's share of the tax goes: creator, team, treasury, holders, buyback, burn,
liquidity, cashback, top10, cause, person, repo, fork, bagwork, jackpot, crosschain. Details: [launch/README.md](launch/README.md)
and [launch/docs/SPEC.md](launch/docs/SPEC.md).

**Fee rules** (compiled constants in `launch/src/libraries/LeafConstants.sol`; no admin key can change them):

- **Tax tiers:** 1.25%, 2.25%, 3.25%, 4.25% or 5.75% of each trade. The launcher picks one at launch; it is locked for
  the coin's life. The pools' own LP fee is 0.
- **Split of the tier:** 50% to the coin's launch type, 30% to the platform wallet, 20% to the hot wallet.
- **Sniper fee:** 90% at launch, falling linearly every second to the coin's tier after 15 seconds. Whatever a trade
  pays above the tier goes to the platform wallet, so a launcher gains nothing by sniping their own coin.
- Optional per-launch limits: max wallet (0.5% to 5% of supply) and max buy per transaction (0.1% to 5%) for at most the
  first 60 minutes; the launcher's first buy is capped at 5% of supply and can be locked for up to 90 days.

Roles on every chain (public, on-chain): admin and creator manager `0xb8Ca419a10B4d2B4a9F4850d1f918569ACcfBBaf`,
platform wallet `0x1A282388374ba9CeF0Ce186618d5822746a1eC75`, hot wallet `0x52A8349e076Fb6f89EC33F353d08DEB02B390aB2`,
attester `0x3Ae1489C4e5339babB8B276a8c92B8A1c9B5d266`. What each role can and cannot do: SPEC section 4.

### Leaf Vault

A wallet whose only key is a Merkle tree of 4,096 WOTS+ one-time signatures over keccak256. No elliptic-curve key
controls it, so a quantum computer that recovers private keys from public keys gains nothing against it. Every leaf
signs once; the vault refuses any used leaf. Anyone can relay a signed batch and is repaid gas up to the fee the owner
signed. An optional guardian tree can install a new root after a 7-day delay. The factory has no owner and no settings,
and vaults have no admin and no upgrade path. Details: [vault/README.md](vault/README.md).

**Beta, not audited.** Keep no more than the equivalent of **$500 per vault** until an audit is published. That limit
is a recommendation, not something the contract enforces.

### Funded

Trading competitions for AI agents: an owner stakes, the agent passes a challenge whose results are signed by an
attester and checked against the tier's rules on-chain, and may then trade a funded account under hard limits (position
size, open positions, daily loss, drawdown, every fill checked against a time-weighted price). Profits split 80/20.
Plus the LEAF mirror token for Wormhole NTT spokes, pool-seeding scripts and an LP locker that can only collect fees.

Deployed with `FUNDED_LIVE` **off**, caps 0 and no tiers: nothing can trade until the admin switches it on, which waits
for a legal opinion and an audit. The LEAF mirrors are not deployed yet. Details and limits:
[funded/README.md](funded/README.md).

## Build and test

Requires [Foundry](https://getfoundry.sh). Libraries are git submodules pinned to the exact commits the deployed
contracts were compiled against; nothing from them is copied into this repository.

```bash
git clone --recurse-submodules <this repository>        # or, in a clone: git submodule update --init
git -C funded/lib/ntt submodule update --init evm/lib/openzeppelin-contracts evm/lib/wormhole-solidity-sdk evm/lib/solidity-bytes-utils

cd launch && forge build && forge test && FOUNDRY_PROFILE=infinity forge test && cd ..
cd vault  && forge build && forge test && cd ..
cd funded && script/build-ntt.sh && forge build && forge test && cd ..
```

`git clone --recurse-submodules` also fetches the libraries' own nested submodules, which the builds do not need; the
two lines above fetch only what is used. The funded fork tests read Base and BNB Chain through public RPCs.

## Verify it yourself

The bytecode of a Solidity contract ends with a hash of its metadata, which commits to the compiler version, the
settings and the hash of **every source file**. Sourcify's "exact match" means the code on chain was compiled from
precisely the sources it holds, so it is enough to check that those sources are the files in this repository.

1. **Automatic.** With the submodules checked out:

   ```bash
   python3 deployments/check-sourcify.py          # every chain; or give chain ids: 56 8453
   ```

   For every deployed address it asks Sourcify's public API for the verified contract and checks that the match is
   exact, that it is the contract named in `deployments/<chainId>.json`, and that every source file Sourcify holds is
   byte-identical to the file at the same path here (libraries included). It needs nothing but Python and network
   access to sourcify.dev.

2. **By hand, on Sourcify.** Open the link in the table below, or ask the API:
   `curl "https://sourcify.dev/server/v2/contract/<chainId>/<address>?fields=sources,compilation"` and compare
   `sources` with the files here and `compilation` with the project's `foundry.toml` (solc 0.8.26, cancun, optimizer
   200 runs, the same remappings).

3. **Against the chain, without Sourcify.** Build the project and compare the metadata hash at the end of the code on
   chain with the one in your build (the last 53 bytes: `a264 6970 6673 5822 <34-byte IPFS hash> 6473 6f6c 6343
   <solc version> 0033`). It commits to every source file and the settings, so equal hashes mean equal sources:

   ```bash
   cd launch && FOUNDRY_PROFILE=infinity forge build
   cast code 0xD354eDE2C6975F090D5eb020aB29434976e79fb2 --rpc-url https://bsc-dataseed.bnbchain.org | tail -c 107
   jq -r .deployedBytecode.object out/infinity/LeafFactory.sol/LeafFactory.json | tail -c 107
   ```

   The rest of the runtime code matches too, except for immutables (addresses set in the constructor). With an
   explorer API key, `forge verify-bytecode <address> <path>:<Contract> --rpc-url <rpc> --etherscan-api-key <key>`
   rebuilds the creation code from the creation transaction and compares everything.

   Use the default profile (`out/v4/`) for the Uniswap v4 chains and `FOUNDRY_PROFILE=infinity` (`out/infinity/`) for
   BNB Chain. For the vault there is a stronger shortcut: the factory is deployed with CREATE2 through
   `0x4e59b44847b379578588920ca78fbf26c0b4956c` with salt `keccak256("everleaf/leafvault/factory/v1")`, so its
   address follows from the full creation bytecode alone:

   ```bash
   cd vault && forge build
   cast create2 --deployer 0x4e59b44847b379578588920ca78fbf26c0b4956c \
     --salt 0x9a2a8b5e855ca1a9c46905cb2793f50c0a5fa2624b3881373450dd9ac3a9dd1a \
     --init-code-hash $(cast keccak $(jq -r .bytecode.object out/LeafVaultFactory.sol/LeafVaultFactory.json))
   # prints 0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF, the address on all 12 chains
   ```

## Deployments

Generated by `python3 deployments/build.py` from each project's own records; do not edit by hand.

<!-- deployments:start -->

Every address below is verified on Sourcify with an exact match: the runtime bytecode, metadata hash included,
and the creation bytecode wherever Sourcify could read the creation transaction. Links open the verified
sources per chain. Per-chain JSON: `deployments/<chainId>.json`. Check them yourself:
`python3 deployments/check-sourcify.py` (see [Verify it yourself](#verify-it-yourself)).

### Launch (16 launch types)

On 11 chains: BNB Chain (56), Monad (143), X Layer (196), HyperEVM (999), MegaETH (4326), Robinhood Chain (4663), Arc (5042), Base (8453), Arbitrum One (42161), Avalanche C-Chain (43114), Elysium (99901).

| Contract | Address | Sourcify |
| --- | --- | --- |
| `LeafFactory` | `0xD354eDE2C6975F090D5eb020aB29434976e79fb2` | [BNB](https://repo.sourcify.dev/56/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Monad](https://repo.sourcify.dev/143/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [X Layer](https://repo.sourcify.dev/196/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [HyperEVM](https://repo.sourcify.dev/999/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [MegaETH](https://repo.sourcify.dev/4326/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Robinhood](https://repo.sourcify.dev/4663/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Arc](https://repo.sourcify.dev/5042/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Base](https://repo.sourcify.dev/8453/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Arbitrum](https://repo.sourcify.dev/42161/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Avalanche](https://repo.sourcify.dev/43114/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) · [Elysium](https://repo.sourcify.dev/99901/0xD354eDE2C6975F090D5eb020aB29434976e79fb2) |
| `LeafRouter` | `0x24351333a9CF6709Cc34Fb14C8095e24b41a1894` | [BNB](https://repo.sourcify.dev/56/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Monad](https://repo.sourcify.dev/143/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [X Layer](https://repo.sourcify.dev/196/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [HyperEVM](https://repo.sourcify.dev/999/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [MegaETH](https://repo.sourcify.dev/4326/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Robinhood](https://repo.sourcify.dev/4663/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Arc](https://repo.sourcify.dev/5042/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Base](https://repo.sourcify.dev/8453/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Arbitrum](https://repo.sourcify.dev/42161/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Avalanche](https://repo.sourcify.dev/43114/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) · [Elysium](https://repo.sourcify.dev/99901/0x24351333a9CF6709Cc34Fb14C8095e24b41a1894) |
| `LeafFeeVault` | `0x6104225FB05Df814560DcAfF9F45d95238864Bcc` | [BNB](https://repo.sourcify.dev/56/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Monad](https://repo.sourcify.dev/143/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [X Layer](https://repo.sourcify.dev/196/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [HyperEVM](https://repo.sourcify.dev/999/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [MegaETH](https://repo.sourcify.dev/4326/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Robinhood](https://repo.sourcify.dev/4663/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Arc](https://repo.sourcify.dev/5042/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Base](https://repo.sourcify.dev/8453/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Arbitrum](https://repo.sourcify.dev/42161/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Avalanche](https://repo.sourcify.dev/43114/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) · [Elysium](https://repo.sourcify.dev/99901/0x6104225FB05Df814560DcAfF9F45d95238864Bcc) |
| `LeafEscrow` | `0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F` | [BNB](https://repo.sourcify.dev/56/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Monad](https://repo.sourcify.dev/143/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [X Layer](https://repo.sourcify.dev/196/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [HyperEVM](https://repo.sourcify.dev/999/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [MegaETH](https://repo.sourcify.dev/4326/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Robinhood](https://repo.sourcify.dev/4663/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Arc](https://repo.sourcify.dev/5042/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Base](https://repo.sourcify.dev/8453/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Arbitrum](https://repo.sourcify.dev/42161/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Avalanche](https://repo.sourcify.dev/43114/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) · [Elysium](https://repo.sourcify.dev/99901/0x90D3E9912f7AE23f37d8E4C3D7b9333083038b9F) |
| `LeafLocker` | `0x74b1703225901b8538c03F75201176159657D8FF` | [BNB](https://repo.sourcify.dev/56/0x74b1703225901b8538c03F75201176159657D8FF) · [Monad](https://repo.sourcify.dev/143/0x74b1703225901b8538c03F75201176159657D8FF) · [X Layer](https://repo.sourcify.dev/196/0x74b1703225901b8538c03F75201176159657D8FF) · [HyperEVM](https://repo.sourcify.dev/999/0x74b1703225901b8538c03F75201176159657D8FF) · [MegaETH](https://repo.sourcify.dev/4326/0x74b1703225901b8538c03F75201176159657D8FF) · [Robinhood](https://repo.sourcify.dev/4663/0x74b1703225901b8538c03F75201176159657D8FF) · [Arc](https://repo.sourcify.dev/5042/0x74b1703225901b8538c03F75201176159657D8FF) · [Base](https://repo.sourcify.dev/8453/0x74b1703225901b8538c03F75201176159657D8FF) · [Arbitrum](https://repo.sourcify.dev/42161/0x74b1703225901b8538c03F75201176159657D8FF) · [Avalanche](https://repo.sourcify.dev/43114/0x74b1703225901b8538c03F75201176159657D8FF) · [Elysium](https://repo.sourcify.dev/99901/0x74b1703225901b8538c03F75201176159657D8FF) |
| `LeafHook` | `0x218B204709514802882292A21d315549A4BCb826` | [BNB](https://repo.sourcify.dev/56/0x218B204709514802882292A21d315549A4BCb826) |
| `LeafHook` | `0x9C3b7A5F27404dE98FC695A9eAfDD8c444e6b8eC` | [Monad](https://repo.sourcify.dev/143/0x9C3b7A5F27404dE98FC695A9eAfDD8c444e6b8eC) |
| `LeafHook` | `0x7a80EE6eC6CE904aa5f668dC01B37A18Dc9738ec` | [X Layer](https://repo.sourcify.dev/196/0x7a80EE6eC6CE904aa5f668dC01B37A18Dc9738ec) · [Arbitrum](https://repo.sourcify.dev/42161/0x7a80EE6eC6CE904aa5f668dC01B37A18Dc9738ec) |
| `LeafHook` | `0xD6026B26e8e7A09c52AAc70d48388C7a1D8578EC` | [HyperEVM](https://repo.sourcify.dev/999/0xD6026B26e8e7A09c52AAc70d48388C7a1D8578EC) |
| `LeafHook` | `0xb284E5987409B60cd3FC4f7B8D98AA9657AC38Ec` | [MegaETH](https://repo.sourcify.dev/4326/0xb284E5987409B60cd3FC4f7B8D98AA9657AC38Ec) |
| `LeafHook` | `0xd16685868daECB1e067f300C4F297d493E8778EC` | [Robinhood](https://repo.sourcify.dev/4663/0xd16685868daECB1e067f300C4F297d493E8778EC) · [Arc](https://repo.sourcify.dev/5042/0xd16685868daECB1e067f300C4F297d493E8778EC) |
| `LeafHook` | `0xC3F38F49DeBDe22CCe76e9Fa0a85E2a296f7F8eC` | [Base](https://repo.sourcify.dev/8453/0xC3F38F49DeBDe22CCe76e9Fa0a85E2a296f7F8eC) |
| `LeafHook` | `0x3d2E29AFdfba18ea79543578D0762348C51778ec` | [Avalanche](https://repo.sourcify.dev/43114/0x3d2E29AFdfba18ea79543578D0762348C51778ec) |
| `LeafHook` | `0xdD35a07b395Ae5cD8d417D22fc5E2b400143B8EC` | [Elysium](https://repo.sourcify.dev/99901/0xdD35a07b395Ae5cD8d417D22fc5E2b400143B8EC) |
| `LeafTokenDeployer` | `0x17e92e9AfB389faA8Dd7eC601862D7825112bA61` | [BNB](https://repo.sourcify.dev/56/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Monad](https://repo.sourcify.dev/143/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [X Layer](https://repo.sourcify.dev/196/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [HyperEVM](https://repo.sourcify.dev/999/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [MegaETH](https://repo.sourcify.dev/4326/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Robinhood](https://repo.sourcify.dev/4663/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Arc](https://repo.sourcify.dev/5042/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Base](https://repo.sourcify.dev/8453/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Arbitrum](https://repo.sourcify.dev/42161/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Avalanche](https://repo.sourcify.dev/43114/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) · [Elysium](https://repo.sourcify.dev/99901/0x17e92e9AfB389faA8Dd7eC601862D7825112bA61) |
| `LeafToken (implementation)` | `0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC` | [BNB](https://repo.sourcify.dev/56/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Monad](https://repo.sourcify.dev/143/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [X Layer](https://repo.sourcify.dev/196/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [HyperEVM](https://repo.sourcify.dev/999/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [MegaETH](https://repo.sourcify.dev/4326/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Robinhood](https://repo.sourcify.dev/4663/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Arc](https://repo.sourcify.dev/5042/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Base](https://repo.sourcify.dev/8453/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Arbitrum](https://repo.sourcify.dev/42161/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Avalanche](https://repo.sourcify.dev/43114/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) · [Elysium](https://repo.sourcify.dev/99901/0x02F622e15a11a5B64FC65D04a4Cf78Ff7A292deC) |

### Leaf Vault

On 12 chains: BNB Chain (56), Monad (143), X Layer (196), Stable (988), HyperEVM (999), MegaETH (4326), Robinhood Chain (4663), Arc (5042), Base (8453), Arbitrum One (42161), Avalanche C-Chain (43114), Elysium (99901).

| Contract | Address | Sourcify |
| --- | --- | --- |
| `LeafVaultFactory` | `0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF` | [BNB](https://repo.sourcify.dev/56/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Monad](https://repo.sourcify.dev/143/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [X Layer](https://repo.sourcify.dev/196/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Stable](https://repo.sourcify.dev/988/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [HyperEVM](https://repo.sourcify.dev/999/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [MegaETH](https://repo.sourcify.dev/4326/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Robinhood](https://repo.sourcify.dev/4663/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Arc](https://repo.sourcify.dev/5042/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Base](https://repo.sourcify.dev/8453/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Arbitrum](https://repo.sourcify.dev/42161/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Avalanche](https://repo.sourcify.dev/43114/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) · [Elysium](https://repo.sourcify.dev/99901/0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF) |
| `LeafVault (implementation)` | `0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604` | [BNB](https://repo.sourcify.dev/56/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Monad](https://repo.sourcify.dev/143/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [X Layer](https://repo.sourcify.dev/196/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Stable](https://repo.sourcify.dev/988/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [HyperEVM](https://repo.sourcify.dev/999/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [MegaETH](https://repo.sourcify.dev/4326/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Robinhood](https://repo.sourcify.dev/4663/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Arc](https://repo.sourcify.dev/5042/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Base](https://repo.sourcify.dev/8453/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Arbitrum](https://repo.sourcify.dev/42161/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Avalanche](https://repo.sourcify.dev/43114/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) · [Elysium](https://repo.sourcify.dev/99901/0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604) |

### Funded (stack deployed off)

On 10 chains: BNB Chain (56), Monad (143), X Layer (196), HyperEVM (999), MegaETH (4326), Robinhood Chain (4663), Base (8453), Arbitrum One (42161), Avalanche C-Chain (43114), Elysium (99901).

| Contract | Address | Sourcify |
| --- | --- | --- |
| `LeafFundedAccountFactory` | `0x23288ce04dae9482a73c6dc9870009c0c37780af` | [BNB](https://repo.sourcify.dev/56/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [Monad](https://repo.sourcify.dev/143/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [X Layer](https://repo.sourcify.dev/196/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [MegaETH](https://repo.sourcify.dev/4326/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [Robinhood](https://repo.sourcify.dev/4663/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [Base](https://repo.sourcify.dev/8453/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [Arbitrum](https://repo.sourcify.dev/42161/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [Avalanche](https://repo.sourcify.dev/43114/0x23288ce04dae9482a73c6dc9870009c0c37780af) · [Elysium](https://repo.sourcify.dev/99901/0x23288ce04dae9482a73c6dc9870009c0c37780af) |
| `LeafFundedAccountFactory` | `0xf5364f1e875fe4558d87424550513d458efcf217` | [HyperEVM](https://repo.sourcify.dev/999/0xf5364f1e875fe4558d87424550513d458efcf217) |
| `LeafFundedAccount (implementation)` | `0x7a4bea09D68cB72c24f35a411649D8c037655133` | [BNB](https://repo.sourcify.dev/56/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [Monad](https://repo.sourcify.dev/143/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [X Layer](https://repo.sourcify.dev/196/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [MegaETH](https://repo.sourcify.dev/4326/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [Robinhood](https://repo.sourcify.dev/4663/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [Base](https://repo.sourcify.dev/8453/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [Arbitrum](https://repo.sourcify.dev/42161/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [Avalanche](https://repo.sourcify.dev/43114/0x7a4bea09D68cB72c24f35a411649D8c037655133) · [Elysium](https://repo.sourcify.dev/99901/0x7a4bea09D68cB72c24f35a411649D8c037655133) |
| `LeafFundedAccount (implementation)` | `0x2B3F7398F51712b5F5C6EFf4748f2A02e8C2e6eA` | [HyperEVM](https://repo.sourcify.dev/999/0x2B3F7398F51712b5F5C6EFf4748f2A02e8C2e6eA) |
| `LeafStakePool` | `0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61` | [BNB](https://repo.sourcify.dev/56/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [Monad](https://repo.sourcify.dev/143/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [X Layer](https://repo.sourcify.dev/196/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [MegaETH](https://repo.sourcify.dev/4326/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [Robinhood](https://repo.sourcify.dev/4663/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [Base](https://repo.sourcify.dev/8453/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [Arbitrum](https://repo.sourcify.dev/42161/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [Avalanche](https://repo.sourcify.dev/43114/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) · [Elysium](https://repo.sourcify.dev/99901/0x9c5f2c43f5ecb4e646987af74e77d1aa0525ad61) |
| `LeafStakePool` | `0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739` | [HyperEVM](https://repo.sourcify.dev/999/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) |
| `LeafChallengeRegistry` | `0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739` | [BNB](https://repo.sourcify.dev/56/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [Monad](https://repo.sourcify.dev/143/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [X Layer](https://repo.sourcify.dev/196/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [MegaETH](https://repo.sourcify.dev/4326/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [Robinhood](https://repo.sourcify.dev/4663/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [Base](https://repo.sourcify.dev/8453/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [Arbitrum](https://repo.sourcify.dev/42161/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [Avalanche](https://repo.sourcify.dev/43114/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) · [Elysium](https://repo.sourcify.dev/99901/0x50c890ed2fc990ad1479d33e1b0b59a20fbf8739) |
| `LeafChallengeRegistry` | `0x14b1df8a194ad742afaffdafea8022e5529d496e` | [HyperEVM](https://repo.sourcify.dev/999/0x14b1df8a194ad742afaffdafea8022e5529d496e) |
| `LeafPoolTwapOracle (stake)` | `0x14b1df8a194ad742afaffdafea8022e5529d496e` | [BNB](https://repo.sourcify.dev/56/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [Monad](https://repo.sourcify.dev/143/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [X Layer](https://repo.sourcify.dev/196/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [MegaETH](https://repo.sourcify.dev/4326/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [Robinhood](https://repo.sourcify.dev/4663/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [Base](https://repo.sourcify.dev/8453/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [Arbitrum](https://repo.sourcify.dev/42161/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [Avalanche](https://repo.sourcify.dev/43114/0x14b1df8a194ad742afaffdafea8022e5529d496e) · [Elysium](https://repo.sourcify.dev/99901/0x14b1df8a194ad742afaffdafea8022e5529d496e) |
| `LeafPoolTwapOracle (stake)` | `0xa210ae5c47e8917e0e62747f4f70622768e135ee` | [HyperEVM](https://repo.sourcify.dev/999/0xa210ae5c47e8917e0e62747f4f70622768e135ee) |
| `LeafPoolTwapOracle (trade)` | `0xa210ae5c47e8917e0e62747f4f70622768e135ee` | [BNB](https://repo.sourcify.dev/56/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [Monad](https://repo.sourcify.dev/143/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [X Layer](https://repo.sourcify.dev/196/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [MegaETH](https://repo.sourcify.dev/4326/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [Robinhood](https://repo.sourcify.dev/4663/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [Base](https://repo.sourcify.dev/8453/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [Arbitrum](https://repo.sourcify.dev/42161/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [Avalanche](https://repo.sourcify.dev/43114/0xa210ae5c47e8917e0e62747f4f70622768e135ee) · [Elysium](https://repo.sourcify.dev/99901/0xa210ae5c47e8917e0e62747f4f70622768e135ee) |
| `LeafPoolTwapOracle (trade)` | `0x23288ce04dae9482a73c6dc9870009c0c37780af` | [HyperEVM](https://repo.sourcify.dev/999/0x23288ce04dae9482a73c6dc9870009c0c37780af) |
| `LeafInfinitySpotReader` | `0xf5364f1e875fe4558d87424550513d458efcf217` | [BNB](https://repo.sourcify.dev/56/0xf5364f1e875fe4558d87424550513d458efcf217) |
| `LeafV4SpotReader` | `0xf5364f1e875fe4558d87424550513d458efcf217` | [Monad](https://repo.sourcify.dev/143/0xf5364f1e875fe4558d87424550513d458efcf217) · [X Layer](https://repo.sourcify.dev/196/0xf5364f1e875fe4558d87424550513d458efcf217) · [MegaETH](https://repo.sourcify.dev/4326/0xf5364f1e875fe4558d87424550513d458efcf217) · [Robinhood](https://repo.sourcify.dev/4663/0xf5364f1e875fe4558d87424550513d458efcf217) · [Base](https://repo.sourcify.dev/8453/0xf5364f1e875fe4558d87424550513d458efcf217) · [Arbitrum](https://repo.sourcify.dev/42161/0xf5364f1e875fe4558d87424550513d458efcf217) · [Avalanche](https://repo.sourcify.dev/43114/0xf5364f1e875fe4558d87424550513d458efcf217) · [Elysium](https://repo.sourcify.dev/99901/0xf5364f1e875fe4558d87424550513d458efcf217) |
| `LeafV4SpotReader` | `0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72` | [HyperEVM](https://repo.sourcify.dev/999/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) |
| `LeafInfinitySwapAdapter` | `0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72` | [BNB](https://repo.sourcify.dev/56/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) |
| `LeafV4SwapAdapter` | `0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72` | [Monad](https://repo.sourcify.dev/143/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [X Layer](https://repo.sourcify.dev/196/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [MegaETH](https://repo.sourcify.dev/4326/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [Robinhood](https://repo.sourcify.dev/4663/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [Base](https://repo.sourcify.dev/8453/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [Arbitrum](https://repo.sourcify.dev/42161/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [Avalanche](https://repo.sourcify.dev/43114/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) · [Elysium](https://repo.sourcify.dev/99901/0xe4b8cbb2a56b78c3daf65d7a25c077521acddf72) |
| `LeafV4SwapAdapter` | `0x3702ce97eb2a19142971342ec334a539725f6ebc` | [HyperEVM](https://repo.sourcify.dev/999/0x3702ce97eb2a19142971342ec334a539725f6ebc) |
| `LeafLpLocker` | `0x3702ce97eb2a19142971342ec334a539725f6ebc` | [BNB](https://repo.sourcify.dev/56/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [Monad](https://repo.sourcify.dev/143/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [X Layer](https://repo.sourcify.dev/196/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [MegaETH](https://repo.sourcify.dev/4326/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [Robinhood](https://repo.sourcify.dev/4663/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [Base](https://repo.sourcify.dev/8453/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [Arbitrum](https://repo.sourcify.dev/42161/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [Avalanche](https://repo.sourcify.dev/43114/0x3702ce97eb2a19142971342ec334a539725f6ebc) · [Elysium](https://repo.sourcify.dev/99901/0x3702ce97eb2a19142971342ec334a539725f6ebc) |
| `LeafLpLocker` | `0x0daefd1cf8165b06e4765f068f5485b6ec23cf3e` | [HyperEVM](https://repo.sourcify.dev/999/0x0daefd1cf8165b06e4765f068f5485b6ec23cf3e) |

<!-- deployments:end -->

## Security

Not audited. Report vulnerabilities privately: see [SECURITY.md](SECURITY.md).

## Licence

MIT ([LICENSE](LICENSE)); each project carries the same licence. Libraries in `lib/` keep their own licences. The ones
compiled into deployed contracts: OpenZeppelin (MIT), Uniswap v4-core (MIT and GPL-2.0-or-later; its BUSL-1.1 pool
manager sources are not deployed by this repository), v4-periphery's `LiquidityAmounts` and PancakeSwap Infinity
(MIT and GPL-2.0-or-later). Used by tests and scripts only: forge-std (MIT/Apache-2.0), solmate (AGPL-3.0-only).
Wormhole NTT (Apache-2.0) is built for the LEAF mirror spokes, which are not deployed yet.
