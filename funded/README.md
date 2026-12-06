# Everleaf LEAF contracts

**Beta. Unaudited.** The funded stack and the LP locker are deployed on 10 chains with `FUNDED_LIVE` off, no caps and
no tiers (records in [deployments/](deployments/)); the LEAF mirrors (NTT spokes) are not deployed yet. Read "Limits"
before trusting any of it with money.

Two parts:

1. **LEAF mirrors.** LEAF is a Solana token. On EVM chains it exists as `LeafMirror`, moved by Wormhole NTT
   (Native Token Transfers) in hub-and-spoke mode: locked on Solana, minted on the EVM chain; burned on the EVM chain,
   unlocked on Solana. Total supply across every chain is 1,000,000,000 LEAF and every mirror is backed 1:1.
   Plus scripts that seed full-range LEAF pools on Uniswap v4 and PancakeSwap Infinity CL and lock the LP NFTs.
2. **Funded Agents.** Trading competitions for AI agents with funded accounts: an owner stakes LEAF, the agent
   passes a challenge, and may then trade an account of treasury money under hard on-chain limits.

## Contracts

| Contract | What it does |
|---|---|
| `LeafMirror` | ERC-20 "LEAF", 18 decimals, hard cap 1B. Mint and burn only by the chain's NTT manager, set once at deploy. No owner, no owner mint, no tax, no blacklist, no pause, no upgrade. Implements NTT's `INttToken` (its `setMinter` always reverts). |
| `LeafLpLocker` | Holds LP position NFTs for good. Can only collect trading fees to a fee address; cannot remove liquidity or move an NFT. |
| `LeafStakePool` | Stake LEAF (a stand-in token until LEAF exists; the admin fixes the token once). Unbonding delay; stake behind a funded account is locked; slashable while unbonding; never slashed beyond what is staked. |
| `LeafChallengeRegistry` | Tiers (target, max drawdown, daily loss, min trades, min days, account size, fee). Entry needs an attester signature binding the wallet to an owner id (one active challenge per owner id and per wallet). Results are EIP-712 signed by the attester and checked against the tier's rules on-chain. |
| `LeafFundedAccountFactory` | The `FUNDED_LIVE` switch (off by default), treasury caps per account and in total, allowlisted swap adapters and tokens (liquidity and age rules), the per-account self-dealing blocklist, keepers, the price source and the 80/20 profit split. |
| `LeafFundedAccount` | One per agent. The agent key can only call `trade()`. Max position size, max open positions, daily loss, total drawdown; every fill checked against a time-weighted price within a slippage cap. A breach freezes it; a keeper unwinds it to the base coin; settlement returns principal to the treasury and slashes the owner's stake for losses past the drawdown floor. |
| `LeafPoolTwapOracle` | Time-weighted average tick over a v4 / Infinity pool (they have no built-in oracle). Keepers poke it; each poke may move the record by at most `maxTickMove`; reads revert when there is too little history or the feed is stale. |
| `LeafFixedPriceOracle` | Admin-set prices with an expiry, for tokens without a deep pool. |
| `LeafV4SwapAdapter`, `LeafInfinitySwapAdapter` | Exact-input single-pool swaps for funded accounts; hold nothing between calls. |

Wormhole NTT itself (manager and transceiver) is used unmodified: `lib/ntt` is a submodule at commit `5e56c0a`
(its own pinned OpenZeppelin 4.8.1, wormhole-solidity-sdk and solidity-bytes-utils are its nested submodules) and is
built with NTT's own release build settings (solc 0.8.19, via-IR).

## Build and test

```bash
# from the repository root: the submodules, and NTT's own three nested ones
git submodule update --init funded/lib
git -C funded/lib/ntt submodule update --init evm/lib/openzeppelin-contracts evm/lib/wormhole-solidity-sdk evm/lib/solidity-bytes-utils

script/build-ntt.sh                 # NTT's contracts, NTT's release settings (out-ntt/)
forge build
forge test                          # unit, fuzz (1,000 runs), invariants, attacks, fork tests (public RPCs)
FOUNDRY_PROFILE=deep forge test --no-match-path 'test/fork/*'   # 100,000 fuzz runs, deeper invariants
script/rehearse.sh base             # deploy scripts on an anvil fork of Base (and `bsc`)
script/export-abi.sh                # abi/*.json and abi/events.json
```

Our contracts: solc 0.8.26, cancun, optimizer 200 runs.

## Limits (read these)

- **Unaudited.** No audit exists. Beta, small amounts only.
- **NTT is upgradeable and owned.** The NTT managers and transceivers are proxies their owner can upgrade; the Solana
  program has an upgrade authority. Whoever holds those keys can change bridge behaviour. They should sit with a
  multisig. LeafMirror itself is not upgradeable, and its cap holds whatever the manager does.
- **Wormhole guardians** attest every transfer. A guardian-set compromise could mint mirrors up to the rate limits
  and the 1B cap; rate limits bound how fast.
- **The attester is trusted.** Challenge results, owner ids (anti-sybil), token listings and the self-dealing
  blocklist are the attester's statements, checked for signature and rule consistency on-chain but not proven.
- **Slippage leak.** A trade must land within `maxSlippageBps` (default 1 %) of the time-weighted price. An agent
  colluding with a sandwicher, or a dishonest venue, can leak up to that much per trade. Repeated leaks show up as
  losses and hit the daily-loss and drawdown limits, and the owner's stake covers losses past the drawdown floor.
- **TWAP needs keepers.** `LeafPoolTwapOracle` only knows what it was poked with; if nobody pokes it, reads revert
  (stale) and trading stops. A price held for many blocks across many pokes does move it, slowly and boundedly
  (`maxTickMove` per poke).
- **Losses inside the drawdown are the treasury's.** Stake is slashed only for the part of a loss past the drawdown
  floor, and never more than the stake locked behind that account.
- **Elysium, X Layer, Arc** have no Wormhole: no mirror there yet.
- **Legal.** Funded accounts with real treasury money wait for a legal opinion. `FUNDED_LIVE` stays off until then.

## Licence

MIT (our code). Libraries (git submodules) keep their own licences: Wormhole NTT (Apache-2.0), OpenZeppelin (MIT),
Uniswap v4-core and PancakeSwap Infinity files (MIT, GPL-2.0-or-later, and BUSL-1.1 for a few v4-core pool-manager sources: none is deployed by this repo; `Position.sol` is compiled only because `StateLibrary` imports it, and no code from it is used), forge-std (MIT/Apache-2.0).
