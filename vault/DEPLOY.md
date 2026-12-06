# Deploying the Leaf Vault factory

**Status: deployed** on Elysium, BNB Chain, HyperEVM, Base, Robinhood Chain, Arbitrum One, Avalanche, Arc, Monad,
X Layer, Stable and MegaETH (records in `deployments/`), all verified on Sourcify (exact match). Nothing in this
repository holds or reads a private key: `script/Deploy.s.sol` takes the signer from the command line.

One transaction per chain deploys `LeafVaultFactory` through the standard CREATE2 deployer
(`0x4e59b44847b379578588920ca78fbf26c0b4956c`, present on Elysium and BNB Chain); the factory's constructor deploys
the `LeafVault` implementation. The same build gives the same addresses on every chain.

| | Address (this build) |
|---|---|
| LeafVaultFactory | `0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF` |
| LeafVault implementation | `0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604` |
| CREATE2 salt | `keccak256("everleaf/leafvault/factory/v1")` = `0x9a2a8b5e855ca1a9c46905cb2793f50c0a5fa2624b3881373450dd9ac3a9dd1a` |

These addresses hold only for this exact source and compiler settings (the bytecode carries a metadata hash of the
sources). Any change to `src/` moves them: re-run the dry run below and use what it prints. Both fork rehearsals
and every mainnet deployment produced exactly these addresses.

## 0. Before you start

```sh
forge build
forge test
FOUNDRY_PROFILE=deep forge test
LEAF_DIFF=true FOUNDRY_PROFILE=diff forge test --match-contract Differential
node --test js/test.mjs
script/rehearse.sh elysium && script/rehearse.sh bsc      # fresh fork rehearsal on today's chain state
```

Gas for the deployment itself: **2,129,587** (measured: factory + implementation through the CREATE2 deployer). At the
rehearsal gas prices that is about 0.00107 HYPE on Elysium (0.5 gwei) and 0.00011 BNB on BNB Chain (0.05 gwei). Fund
the deployer with a few times that to be safe.

## 1. Import the deployer key once (owner, on the owner's machine)

```sh
cast wallet import everleaf-deployer --interactive    # prompts for the key and a password; stored encrypted in ~/.foundry/keystores
cast wallet address --account everleaf-deployer
```

A hardware wallet works too: replace `--account everleaf-deployer` with `--ledger` below.

## 2. Elysium (chain 99901)

```sh
# dry run: prints the factory address, sends nothing, writes nothing
forge script script/Deploy.s.sol --rpc-url elysium

# deploy
forge script script/Deploy.s.sol --rpc-url elysium --account everleaf-deployer --broadcast --slow

# verify on Sourcify (exact match: https://sourcify.dev/server/v2/contract/99901/<address>)
forge verify-contract 0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF src/LeafVaultFactory.sol:LeafVaultFactory \
  --chain 99901 --verifier sourcify --watch
forge verify-contract 0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604 src/LeafVault.sol:LeafVault \
  --chain 99901 --verifier sourcify --watch \
  --constructor-args $(cast abi-encode "constructor(address)" 0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF)
# and on the Kinetiq explorer (Blockscout), which wallet scanners read: the same two commands with
#   --verifier blockscout --verifier-url https://elysium.kinetiq.xyz/api/ --skip-is-verified-check
```

## 3. BNB Chain (chain 56)

```sh
forge script script/Deploy.s.sol --rpc-url bsc
forge script script/Deploy.s.sol --rpc-url bsc --account everleaf-deployer --broadcast --slow

forge verify-contract 0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF src/LeafVaultFactory.sol:LeafVaultFactory \
  --chain 56 --verifier sourcify --watch
forge verify-contract 0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604 src/LeafVault.sol:LeafVault \
  --chain 56 --verifier sourcify --watch \
  --constructor-args $(cast abi-encode "constructor(address)" 0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF)
# BscScan as well (needs an API key): add --verifier etherscan --etherscan-api-key $BSCSCAN_API_KEY
```

## 4. After deploying

- `deployments/<chainId>.json` is written by the broadcast run (factory, implementation, code hashes, block). Commit it.
- Check: `cast call <factory> "implementation()(address)" --rpc-url <chain>` returns the implementation address, and
  `cast code <implementation>` is not empty.
- First real use (owner-approved funds, deposit cap in force): create a vault from the app, deposit a small amount,
  transfer, ERC-20 transfer, regrow, and a guardian recovery (7 days), relayed by the relayer account. Record the
  transaction hashes next to the deployment record.
- The relayer account only needs gas money. It is repaid by each vault, capped by what the owner signs.

The factory has no owner and no settings, so there is nothing to configure after deployment, and nothing anyone can
change later.
