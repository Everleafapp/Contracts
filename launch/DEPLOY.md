# Deploying the Leaf launch contracts

The contracts are deployed on 11 chains: see `deployments/<chainId>.json`. This is how a deploy works, for review or
for a new chain.

## Order and addresses

`script/Deploy.s.sol` deploys six contracts from the deployer's nonces 0-5: router, fee vault, escrow, token deployer
(which creates the token implementation), locker (which creates the hook with a CREATE2 salt mined at deploy time
against the predicted locker, `LeafDeploy.mineHookSalt`), factory. With the same deployer at nonce 0 and the same
bytecode, every chain gets the same addresses for all but the hook (its address depends on the chain's PoolManager).

## Dry run first

The script is a dry run unless `LEAF_BROADCAST=true` **and** `--broadcast` are both given, and a live run also needs
`LEAF_CONFIRM_CHAIN` equal to the chain id. Every address comes from the environment (see the header of
`script/Deploy.s.sol` for the full list: deployer, pool manager, Permit2, admin, platform wallet, hot wallet, creator
manager, distributor, attester, target range).

```bash
# Uniswap v4 chains
forge script script/Deploy.s.sol --rpc-url <chain>
# BNB Chain (PancakeSwap Infinity)
FOUNDRY_PROFILE=infinity forge script script/Deploy.s.sol --rpc-url bsc
```

A live run on a mainnet refuses a raw key from the environment: sign with `--ledger` or an encrypted
`--account` keystore, with `--sender` equal to `LEAF_DEPLOYER`. Never put a key in this repository.

## Verify

```bash
forge verify-contract <address> src/LeafFactory.sol:LeafFactory --chain <chainId> --verifier sourcify --watch
```

Constructor arguments are read from the creation transaction. The top-level README explains how to check the deployed
bytecode against Sourcify yourself.
