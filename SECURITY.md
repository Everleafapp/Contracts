# Security

## Status

**None of these contracts has been audited.** They are tested (unit, fuzz, invariant, attack and fork suites in each
project) and reviewed internally, which is not an audit. Treat everything here as beta and use small amounts.

- **Leaf Vault:** keep no more than the equivalent of **$500 per vault** until an audit is published. The contract does
  not enforce this; it is our recommendation.
- **Launch:** live on 11 chains. Fees, the split and the sniper fee are compiled constants; the roles below can still
  change future-launch settings within compiled caps.
- **Funded:** deployed with `FUNDED_LIVE` off, caps 0 and no tiers. It will not be switched on before an audit.

## Reporting a vulnerability

Please report privately, not in a public issue: use GitHub's private vulnerability reporting on this repository, or
email `leaf@everleaf-app.xyz`. Include the contract, the chain and address if it is about a deployment, and a
reproduction (a Foundry test is ideal). We will acknowledge the report, keep you informed, and credit you if you wish.

Do not test against live deployments with other people's funds. Fork a chain with `anvil --fork-url` instead; every
project's tests show how.

## Scope

In scope: everything under `launch/src`, `launch/variants/*/Dex.sol`, `vault/src` and `funded/src`, at the addresses
listed in the README.

Out of scope: the libraries in `lib/` (report those upstream), test and script code, and the DEX contracts the launch
contracts sit on (Uniswap v4, PancakeSwap Infinity).

## Trust assumptions (by design, not bugs)

- **Launch admin** (`0xb8Ca419a10B4d2B4a9F4850d1f918569ACcfBBaf`): changes settings for future launches within the
  compiled caps, lists quote tokens, causes and bridge calls, pauses new launches, rotates the platform and hot wallets
  and the bots. It cannot touch a live token, its tier, its liquidity or its launch type, and cannot change the tiers,
  the 50/30/20 split or the sniper fee. Full list: `launch/docs/SPEC.md`, section 4.
- **Distributor and attester bots** pay out launch-type pots within each type's rules and link social accounts to
  wallets (usable only after a 24-hour delay). They cannot move direct balances.
- **Creator manager** can propose a creator takeover, only with notice and the new creator's acceptance; the admin can
  cancel it.
- **DEX owners** (Uniswap governance, PancakeSwap) keep the powers their DEX gives them, for example protocol fees and,
  on PancakeSwap Infinity, pausing.
- **Leaf Vault** has no owner and no admin. A vault is as safe as its seed and the software that signs with it: signing
  twice with one leaf leaks key material.
- **Funded:** the attester's signed statements (challenge results, owner ids, token listings) are trusted, checked for
  signature and rule consistency on-chain. TWAP oracles need keepers. Wormhole NTT managers are upgradeable by their
  owner. See `funded/README.md`, "Limits".

## Keys

No private key, mnemonic or keystore belongs in this repository, and none is in its history. Deploy scripts read
signers from the command line (`--ledger`, `--account`) or the environment at run time.
