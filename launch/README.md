# Leaf launch contracts

The Everleaf launchpad: one source tree, two builds. Uniswap v4 chains (Elysium, Robinhood Chain, HyperEVM, Base, Arc,
Arbitrum One, Avalanche, Monad, X Layer, MegaETH) use the default build; BNB Chain (PancakeSwap Infinity CL) uses
`FOUNDRY_PROFILE=infinity`. The only difference between the builds is the `@dex/` remapping, which picks
`variants/v4/` or `variants/infinity/`.

**Deployed on 11 chains, verified on Sourcify (exact match). Not audited.** Spec: [docs/SPEC.md](docs/SPEC.md).
Addresses: [deployments/](deployments/) and the table in the [top-level README](../README.md#deployments).

## Sixteen launch types

One shared order with the site and the server (`LaunchType` in `src/interfaces/ILeafLaunchpad.sol`):

| # | id | # | id | # | id | # | id |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 0 | creator | 4 | buyback | 8 | top10 | 12 | fork |
| 1 | team | 5 | burn | 9 | cause | 13 | bagwork |
| 2 | treasury | 6 | liquidity | 10 | person | 14 | jackpot |
| 3 | holders | 7 | cashback | 11 | repo | 15 | crosschain |

## Fees (compiled constants, `src/libraries/LeafConstants.sol`)

- **Tax tiers:** 1.25%, 2.25%, 3.25%, 4.25% or 5.75% of each trade, taken by the hook on the quote leg. Picked at launch
  and locked for the coin's life. The pools' own LP fee is 0.
- **Split of the tier:** 50% to the coin's launch type, 30% to the platform wallet, 20% to the hot wallet. No key can
  change it.
- **Sniper fee:** 90% at launch, falling linearly each second to the coin's tier at 15 seconds. Everything a trade pays
  above the tier goes to the platform wallet, so a launcher gains nothing by sniping their own coin.

## Contracts

Deployed per chain: `LeafRouter`, `LeafFeeVault`, `LeafEscrow`, `LeafTokenDeployer` (which holds the `LeafToken`
implementation), `LeafLocker` (which deploys `LeafHook` with a mined CREATE2 salt) and `LeafFactory`. Each launch
deploys one `LeafToken` clone. Shared types: `src/interfaces/ILeafLaunchpad.sol`; constants:
`src/libraries/LeafConstants.sol`.

## Build and test

```bash
git submodule update --init launch/lib            # from the repository root
cd launch
forge build                             # Uniswap v4 build
FOUNDRY_PROFILE=infinity forge build    # PancakeSwap Infinity build
forge test                              # Uniswap v4 build
FOUNDRY_PROFILE=infinity forge test     # PancakeSwap Infinity build
script/test-all.sh                      # both
forge test --isolate --match-path test/gas/Gas.t.sol -vv   # gas per action and per launch type
LEAF_FORK=true forge test --match-path "test/fork/*" -j 1  # live public RPCs, read-only, skipped otherwise
LEAF_DIFF=true FOUNDRY_PROFILE=diff forge test --match-contract Differential   # against model/curve_model.py (ffi)
script/export-abi.sh                    # abi/v4 and abi/infinity, after `forge build` on both profiles
```

Compiler: solc 0.8.26, EVM cancun, optimizer 200 runs (the fee vault must stay under the 24,576-byte limit).

Layout: `src/` the contracts; `variants/{v4,infinity}/` what differs per DEX; `test/` one suite for both builds;
`test/fixtures/` production DEX bytecode; `script/Deploy.s.sol` the deploy (dry run by default, every address from the
environment); `script/lib/LeafDeploy.sol` the deploy logic shared with the tests; `script/TypeTests.s.sol` the live
test of every launch type. Deploying: [DEPLOY.md](DEPLOY.md).

## Dependencies

Git submodules in `lib/`, pinned to the exact commits the deployed contracts were compiled against (each file the
build reads is byte-identical to what was verified on Sourcify):

| Path | Upstream | Commit |
| --- | --- | --- |
| `lib/forge-std` | foundry-rs/forge-std | `bf647bd` (v1.16.2) |
| `lib/openzeppelin-contracts` | OpenZeppelin/openzeppelin-contracts | `cab1993` (v5.7.0) |
| `lib/v4-core` | Uniswap/v4-core | `e50237c` (v4.0.0) |
| `lib/v4-periphery` | Uniswap/v4-periphery | `c6e4754` (only `LiquidityAmounts.sol` is used) |
| `lib/solmate` | transmissions11/solmate | `4b47a19` (the commit v4-core pins) |
| `lib/infinity-core` | pancakeswap/infinity-core | `3891d0c` |
| `lib/infinity-periphery` | pancakeswap/infinity-periphery | `b22d04b` (only `LiquidityAmounts.sol` is used) |

## Licence

MIT for our code ([LICENSE](LICENSE)). Each library keeps its own licence.
