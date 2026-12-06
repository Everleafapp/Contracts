# Leaf EVM contracts: specification

Status: built and tested on both builds, rehearsed on anvil forks, and deployed on 11 chains (records in
`deployments/`, every contract verified on Sourcify with an exact match). **Not audited.** An outside audit is still to
come; use small amounts.

## 1. What it is

A token launchpad on EVM chains with Uniswap v4 or PancakeSwap Infinity. Elysium is the first target; DEPLOY.md lists
the chains and the deploy steps.

| Chain | Id | Gas | DEX | Build |
| --- | --- | --- | --- | --- |
| Elysium | 99901 | HYPE | Uniswap v4 (Uniswap's own Elysium deployment, PoolManager `0xE2e1...23F1`) | default |
| Robinhood Chain | 4663 | ETH | Uniswap v4 | default |
| HyperEVM | 999 | HYPE | Uniswap v4 | default |
| Base | 8453 | ETH | Uniswap v4 | default |
| Arc | 5042 | USDC (native, 18 decimals) | Uniswap v4 | default |
| BNB Chain | 56 | BNB | PancakeSwap Infinity CL | `FOUNDRY_PROFILE=infinity` |

Every launch deploys a token and opens its pool in one transaction, with the whole supply locked in two positions
shaped like a bonding curve: 800M tokens from the launch price to the graduation price, 200M from there to the bottom
of the range. There is no migration: graduation is a price level, flagged by the hook. The pool trades on any route of
its DEX from the first block. Nothing can remove the liquidity, and the pool's LP fee is 0: the hook takes the tax.

Quotes: the chain's native coin by default, or an ERC-20 the admin listed (or any ERC-20 with 6-18 decimals that moves
exactly, where `unlistedQuotesAllowed` is on; off by default). The token's address is always above its quote's, so the
quote is always currency0 and one set of curve maths serves every pair.

## 2. One codebase, two builds

`src/` is one set of contracts. The only thing that differs between builds is the `@dex/` remapping, which picks
`variants/v4/` or `variants/infinity/`. Each holds:

- `Dex.sol`: the DEX's types, the pool key, tick maths names and one-line settlement forwards (`DexBase`, `DexCallback`,
  `DexHook`). No Leaf logic.
- `DexTest.sol`: installs the production bytecode at its real addresses for tests, and reads pool state.
- `UniversalRouterLib.sol`: the exact router encoding the front end must send, per build.
- `DexTrustTests.sol`: tests of what the DEX's owner can do, which differ per DEX.

Forge compiles only what `src/`, `test/` and `script/` reach, so each build sees one variant. `forge test` runs v4;
`FOUNDRY_PROFILE=infinity forge test` runs Infinity; the same test files run on both. The differences that matter:

| | Uniswap v4 | PancakeSwap Infinity |
| --- | --- | --- |
| Settlement | on the PoolManager (`unlock`) | on the Vault (`lock`) |
| Hook permissions | bits in the hook's address, salt mined at deploy | `getHooksRegistrationBitmap`, repeated in the pool key's `parameters` |
| ERC-6909 ids | `currency.toId()` | the currency |
| Owner powers | protocol fee up to 0.1% per direction | pause of swaps and liquidity; protocol fee up to 0.4% per direction |
| Permit2 | Uniswap's canonical | PancakeSwap's own, `0x31c2...c768` |

## 3. Contracts

| Contract | Role |
| --- | --- |
| `LeafFactory` | launches tokens; future-launch config within hard caps; two-step admin |
| `LeafTokenDeployer` | holds the token implementation; deploys one EIP-1167 clone per launch with CREATE2 |
| `LeafToken` | the ERC-20: a clone whose name, metadata and terms are in its own bytecode |
| `LeafLocker` | opens and seeds each pool, runs the capped first buy, owns the liquidity forever. Deploys the hook |
| `LeafHook` | takes the tax on the quote leg in all four swap modes, sniper fee, max buy, locker-only pool creation and liquidity, no donations, graduation flag, price guard |
| `LeafFeeVault` | books every fee as ERC-6909 claims per currency, split 50/30/20; claims, direct payouts, the launch types' pots (payouts, cashback, buyback, liquidity, parent burn), platform sweep, hot-wallet sweep, skim, hand-off, takeover |
| `LeafEscrow` | per-account balances (one per account hash and currency, across every coin) for fees owed to an X or GitHub account; account-to-wallet links; Crosschain pot releases into listed bridge calls |
| `LeafRouter` | the site's thin router: one swap per call, exact in or out, native or ERC-20, plain approval or Permit2 |

## 4. Roles

| Role | Can | Cannot |
| --- | --- | --- |
| Factory admin (Safe on mainnet) | future-launch settings within compiled caps; list quotes; pause new launches; replace distributor, creator manager and attester; rotate the platform wallet and the hot wallet; list or delist causes for future Cause launches; cancel a takeover; cancel a pending account link; propose an account re-link (7-day delay); list bridge calls | touch a live token, its tier, its liquidity or its launch type; change tiers, the 50/30/20 split or the sniper fee (constants); move an account balance without the linked wallet's 7-day chance to stop it |
| Platform wallet | receives the platform share (30% of the tier and every sniper surplus) and launch fees | nothing else |
| Hot wallet | receives 20% of every tier | nothing else |
| Attester (ops bot at first) | link an account hash that has no link to a wallet; the link is usable only after `linkDelay` (24 hours); cancel a pending link | change or remove a live link; link an account twice; move any money |
| Treasury or cause wallet | receives the coin's part on Treasury or Cause, fixed at launch | nothing else |
| Distributor (ops bot) | pay a payout pot (Holders, Top10, Repo, Bagwork, Jackpot) to addresses within the type's cap, or to account balances (`creditAccounts`); credit a Cashback pot to traders; spend a Buyback, Liquidity or Fork pot on `buyback` or `addLiquidity`; release a Crosschain pot into a listed bridge call | touch any direct balance (creator, team, treasury, cause, the creator half of Repo and Fork, credited cashback); withdraw a spend-only pot to an address; move a Person pot anywhere but its own account; touch an account balance |
| Linked wallet | claim its account's balance, to any address; move its own link at once; cancel an admin re-link | claim another account |
| Creator manager | propose a takeover, with notice; the admin can cancel | take effect without the notice and the new creator's acceptance |
| Creator | claim its balance (Creator type, the creator half of Repo and Fork); hand the role over | change the tier, the type or the split |
| Team wallet | claim its share | move its share to another address (see section 11) |
| Trader | claim the cashback credited to it | claim anyone else's |
| Anyone | sweep to the platform wallet; sweep to the hot wallet; push a Treasury or Cause balance to its wallet; settle a Person pot into its account; pay a linked account out to its wallet; carry out a matured re-link; skim excess to the platform wallet; launch | choose where a sweep, push, settle, pay-out or skim pays |

The platform and hot wallets come from the constructor (`script/Deploy.s.sol` reads them from the environment) and
must be the same addresses on all chains. No wallet address is compiled in.

**Trust assumption: the distributor holds every pot.** A compromised distributor can pay a payout pot to any address
(within the type's recipient cap), credit a Cashback pot to itself, or spend a spend-only pot at a bad price, up to all of
it. Nothing on chain checks who a pot is for: the amounts and recipients are worked
out off chain and `withdrawPot` takes them as given. The nonce stops a resend, not a theft. The loss is bounded by the
pots, and by what the admin's `setDistributor` stops once it notices. A key that holds this role should be treated as
holding those balances.

### 4a. Account escrow and its trust model

Fees owed to a person who has no wallet on Leaf yet (a Person coin's whole part; a Repo contributor or Bagwork winner the
distributor pays by account) wait in `LeafEscrow`, one balance per **account hash** and currency, across every coin.
The account hash is `keccak256` of the provider and the provider's user id, computed by the server (the contracts treat it
as an opaque non-zero `bytes32`); a Person coin fixes it at launch as its `ref`. `accountBalance(hash, currency)` is public.

- **In.** `settlePerson(token)`, by anyone, moves a Person coin's whole pot to the account fixed at its launch; nobody
  chooses anything. `creditAccounts(token, hashes, amounts, nonce)`, by the distributor, pays part of a payout pot to
  accounts instead of wallets. The vault refuses every other path for a Person pot (`WrongLaunchType`).
- **Link.** The attester calls `link(hash, wallet)` once the person has signed in. It is refused if the account already
  has a pending or live link (`AlreadyLinked`). The link becomes usable `linkDelay` later (24 hours in the deploy
  configuration, at most 7 days); until then the admin or the attester can `cancelLink`.
- **Out.** Once live, the wallet claims with `claimAccount(hash, currency, to)`, and anyone can `payAccount(hash,
  currency)`, which pays only the linked wallet (the ops bot does this so new fees reach the person without waiting).
- **Re-link.** Only the admin can move a live link to another wallet, with `proposeRelink`: it waits `RELINK_DELAY` (7
  days), can then be carried out by anyone for `RELINK_WINDOW` (7 days), and the linked wallet can `cancelRelink` at any
  time before. The linked wallet can also move its own link at once with `transferLink`.

What each role can and cannot take:

| If this key is stolen | It can | It cannot |
| --- | --- | --- |
| **Attester** | link *unlinked* accounts to its own wallet. Each such link waits `linkDelay` before it can claim. If the admin calls `setAttester(new, true)` inside that window, every link the old attester made that has not matured stops counting, in one transaction, and nothing is lost. The server watches every `AccountLinked` event and must match each against a link it made. | change, cancel or claim a **live** link; claim anything before the delay; move any balance itself; touch the vault. Accounts already linked are safe. **What it can take:** the balances of accounts that are unlinked, if nobody voids its links within `linkDelay`. |
| **Distributor** | choose which accounts (or wallets) a Repo, Bagwork, Holders, Top10 or Jackpot pot pays, up to the whole of each pot, exactly as it can with `withdrawPot`; release a Crosschain pot into a listed bridge call whose order pays an address of its choosing on the destination chain (the contract cannot read the bridge order; see section 4b). | move a Person pot anywhere but its own account; touch any account balance once credited; touch any direct balance; send a Crosschain pot to any target or function the admin did not list. |
| **Admin** | propose a re-link of any live account to a wallet of its choosing; void pending links; list bridge calls; rotate the platform and hot wallets (redirecting their unpaid shares). | take an account balance without a 7-day delay during which the linked wallet sees `RelinkProposed`, can cancel it and can claim everything first; change the split; touch a creator's, team's, treasury's or cause's balance. |
| **Linked wallet** | claim its own account and move its own link. | claim any other account. |

Accounts that never sign in are the exposed ones: their balances wait indefinitely and are protected only by the
attester's delay and the admin's watch. Nothing on chain expires or sweeps them.

### 4b. Cross-chain pots

A Crosschain coin (type 15, native pairs only) keeps its 50% as a pot for one destination fixed at launch: a chain id and a
20-byte (EVM) or 32-byte (Solana) address, stored in the factory (`destinationOf`). The distributor releases it with
`LeafEscrow.releaseCrosschain(token, amount, target, data, nonce)`: only into a `(target, selector, calldata length)` the
admin listed (`setBridgeCall`), with the whole amount as the call's value, reverting if the call fails or anything comes
back. The `CrosschainReleased` event carries the fixed destination, so anyone can compare it with the bridge's public record
of the order in `data`. The contract cannot check that order itself: a stolen distributor key can bridge a Crosschain pot to
its own address. The creator can instead claim the pot on the source chain at any time (`claimCreator`).

## 5. Fees

### Tiers

Five tax tiers, picked at launch and locked, with no way to change them: **1.25%, 2.25%, 3.25%, 4.25%, 5.75%** of each
trade. `taxBps = 0` at launch means the default, 1.25%. Anything else reverts `InvalidTax`.

### Where the tax is taken

Always on the quote leg, in pips, rounded up (rounding never favours the trader). `f` is the rate.

| Swap | Quote is | Hook | Fee |
| --- | --- | --- | --- |
| exact-in buy | specified input | `beforeSwap` | `ceil(G·f)` of the gross input G |
| exact-out sell | specified output | `beforeSwap` | `ceil(X·f/(1-f))` on top of the net output X |
| exact-out buy | computed input | `afterSwap` | `ceil(P·f/(1-f))` on top of what the pool took |
| exact-in sell | computed output | `afterSwap` | `ceil(G·f)` of what the pool paid |

All four charge the same fraction of the gross quote leg. A price-limited exact-in buy or exact-out sell that would
stop early reverts `PartialFill`, since its fee was sized on the full amount. The first buy is the one exception (it
stops at its cap by design, and the fee is on the amount it sized).

The fee is an ERC-6909 claim minted to the fee vault during the swap. Nothing moves until the swap's own lock settles,
so the fee never depends on other pools' balances.

### The split

`LeafFeeVault.credit` books every unit of the fee, in the quote. `tier` is the coin's tier in pips, stored in its `Coin`
slot at launch, and `rate` what the hook charged:

```
coin     = fee × (tier × 50%) / rate     (50% of the tier on the trade, in all four modes, at any rate; rounded down)
hot      = fee × (tier × 20%) / rate     (20% of the tier, the same way; rounded down)
platform = fee − coin − hot              (the rest: 30% of the tier, all rounding, and everything above the tier)
```

`COIN_TAX_BPS = 5000`, `PLATFORM_TAX_BPS = 3000`, `HOT_TAX_BPS = 2000` are constants in `LeafConstants`, the same on every
chain; no key can change them. So every unit is booked (`platform + hot + coin == fee`, event `FeeCredited`) and rounding
goes to the platform. `tier × 50%` and `tier × 20%` are whole numbers of pips at all five tiers. The hook's `rate` is never
under the tier, so coin + hot is at most 70% of the tier on the trade, below the fee, and the subtraction cannot underflow; `fee × share` cannot overflow,
since a fee fits in 127 bits and the share in 16.

| Tier | Coin (50%) | Platform (30%) | Hot wallet (20%) |
| --- | --- | --- | --- |
| 1.25% | 0.625% | 0.375% | 0.25% |
| 2.25% | 1.125% | 0.675% | 0.45% |
| 3.25% | 1.625% | 0.975% | 0.65% |
| 4.25% | 2.125% | 1.275% | 0.85% |
| 5.75% | 2.875% | 1.725% | 1.15% |

The hot wallet's share is kept per coin (`hotOwed`, `hotPaid`) and paid by `sweepHot(tokens)`, which anyone may call and
which pays only `hot()`. `sweep(tokens)` pays only the platform. The factory admin rotates the hot wallet with `setHot`;
the next `sweepHot` pays the new wallet, unpaid balance included.

All of the coin's part goes one way, by launch type (one list for the contracts, the server, the site and the app):

| # | Type | The coin's part goes to | Paid by |
| --- | --- | --- | --- |
| 0 | `Creator` (default) | the creator's wallet | creator `claimCreator` |
| 1 | `Team` | 2-10 wallets by bps, fixed at launch | each wallet's `claimCreator` |
| 2 | `Treasury` | one wallet the creator names at launch (a Safe is fine) | anyone `payBeneficiary` |
| 3 | `Holders` | pot | distributor `withdrawPot` (any number of wallets) |
| 4 | `Buyback` | pot | distributor `buyback` (the coin, burned) |
| 5 | `Burn` | never reaches the vault: the hook buys the coin with it at the end of the same swap and burns it | the hook, in every trade |
| 6 | `Liquidity` | pot | distributor `buyback` before graduation; `addLiquidity` after it |
| 7 | `Cashback` | pot | distributor `creditCashback`, then each trader's `claimCashback` |
| 8 | `Top10` | pot | distributor `withdrawPot` (at most 10 wallets a payout) |
| 9 | `Cause` | one wallet from the admin's cause list, copied into the coin at launch | anyone `payBeneficiary` |
| 10 | `Person` | the account's escrow balance (`ref` = its account hash) | anyone `LeafEscrow.settlePerson`; then the linked wallet's `claimAccount` |
| 11 | `Repo` | half the creator's, half a pot for a GitHub repo's contributors (`ref`) | creator `claimCreator`; distributor `withdrawPot` |
| 12 | `Fork` | half the creator's, half a pot spent on the parent coin (`beneficiary`) | creator `claimCreator`; distributor `buyback` (the parent, burned) |
| 13 | `Bagwork` | pot | distributor `withdrawPot` (any number of wallets) |
| 14 | `Jackpot` | pot | distributor `withdrawPot` (one winner a payout) |
| 15 | `Crosschain` | pot for an address on another chain fixed at launch (native pairs only) | distributor `LeafEscrow.releaseCrosschain` into a listed bridge call; or the creator's `claimCreator` on this chain |

The values are ABI: new ones go at the end and none ever moves. `Role` in the `Paid` event repeats them (a pot payout's
role is its coin's type for 0-14; the creator half of Repo and Fork pays `Role.Creator`), then `Platform` (15), `Legacy`
(16), `Hot` (17) and `Crosschain` (18, a Crosschain pot leaving through the escrow).
Launch terms: Treasury and Cause need `beneficiary` (a wallet, not a system contract; Cause must be listed), Fork needs
`beneficiary` = a coin of this deployment on the same quote, Person and Repo need `ref` ≠ 0; every other type must leave
both empty.

On a Team coin a wallet's lifetime earnings are `floor(teamAccrued × bps / 10,000)`, and wallet 0 takes what that rounding
leaves, so they always sum to `teamAccrued`. A claim writes only that wallet's `memberPaid`, and swaps never touch the
wallets, so a rejecting wallet hurts only itself.

### Anti-sniper

The same line as Leaf's Meteora launches: 90% in the launch's second, then
`900,000 − (900,000 − tier) × elapsed / 15` pips, one step per whole second, reaching the tier at 15 seconds. The first
buy, in the launch transaction, pays the tier. Buys and sells pay the same rate.

**Decision: the sniper surplus goes to the platform wallet only.** Inside the window the coin still gets 50% of its tier on
the trade (not 50% of the rate) and the hot wallet 20% of the tier, and the platform wallet keeps everything above. On Solana's Meteora launches the pool's fee
is split in fixed shares, so the coin shares the surplus there. Here it does not, because a launcher must gain nothing by
sniping their own coin. A self-snipe gets back what the same trade would earn the coin at the tier, and pays the rate: at
the top tier in the window's last second, the closest it comes, it pays 11.37% and gets 2.875% back.

### Launch fee

Native, 0 by default, capped at 0.1 of the native coin, paid straight to the platform wallet in the launch.

## 6. Buyback

`buyback(token, amount, minTokensOut, deadline, nonce)`, on the fee vault.

- **Role:** the distributor only (`NotDistributor`). Rotating the distributor moves the right at once.
- **Spends only that coin's pot:** the coin must be `Buyback`, `Liquidity` before graduation (`AlreadyGraduated` after)
  or `Fork` (`WrongLaunchType` otherwise), and `amount` at most its `coinOwed` (`AmountTooHigh`). Buyback and Liquidity
  buy the coin itself, Fork buys its parent; the bought coin is burned either way (`BuybackBurned` or `ParentBurned`).
  These pots have no other way out: `withdrawPot` refuses them.
- **Slippage:** `minTokensOut` must be non-zero (`ZeroAmount`) and the buy reverts under it (`Slippage`). `deadline` stops
  a stuck transaction running later at a stale price. The bot computes the minimum from a quote at send time.
- **Burns, not a dead address.** The vault takes the tokens and calls the token's own `burn`, so `totalSupply` falls by
  exactly what was bought. Reasons: supply on every explorer is right without a dead-address convention; nothing needs
  trusting that a dead address is dead; and no tokens sit anywhere for anyone to count.
- **Retry:** a revert changes nothing, including the nonce, so any failure can be resent as it is. `nonce` must equal
  `potNonce(token)` and moves on success, so resending a buyback that did land reverts `StaleNonce` instead of spending
  twice. The bot needs no idea whether its last transaction landed.
- **Normal trade:** the buy pays the coin's tier. The platform gets its share and the coin's part of that tax returns to
  the pot, so `potAfter` is above `pot − amount`. It respects the max buy in a limits window. It is refused in the sniper
  window (`SniperWindowOpen`), where it would pay up to 90%. The vault is exempt from the max wallet for the moment it
  holds the tokens.
- **Paid from claims:** the swap's quote comes from burning the vault's own claim, so no quote leaves the settlement
  contract, and the claims invariant holds through the buy.
- **Events:** `BuybackBurned(token, nonce, quoteSpent, tokensBurned, potAfter)`, plus the hook's `SwapFee` and the DEX's
  `Swap`, and the token's `Transfer` to the zero address.

`withdrawPot` carries the same nonce, so a resent pot payout cannot pay twice.

## 6a. Pots and direct payouts

Every type but Burn keeps the coin's part in `coinOwed` (Repo and Fork keep the creator half in `creatorOwed`).
`potOf(token)` returns the pot's tag (the coin's type), what is in it, what has left it and the next nonce.

- **Direct balances** are paid only to wallets fixed at launch: `claimCreator`/`claimCreatorAmount` (creator, team wallet,
  creator half) and `payBeneficiary` (Treasury, Cause; anyone may call, it pays the fixed wallet). The distributor and the
  admin have no path to them.
- **Payout pots** (`withdrawPot`): Holders, Repo and Bagwork any number of wallets, Top10 at most 10, Person and Jackpot
  exactly one (`TooManyRecipients`). Only the distributor (`NotDistributor`), carrying `potNonce` (`StaleNonce`), up to
  `coinOwed` (`AmountTooHigh`). `Paid` carries the coin's type as the role.
- **Cashback** (`creditCashback`): the distributor moves part of the pot to traders' own balances (`cashbackOf`); each trader
  claims its own with `claimCashback`. Credited cashback is the trader's: nothing can take it back.
- **Liquidity** (`addLiquidity`, after graduation): the vault hands the locker its claim; the locker adds a quote-only
  position from the first tick above the price to the launch price, owned forever like the launch positions, settles it
  with the claim and hands back the rounding. Before graduation the pot is bought and burned with `buyback`.
- **Burn** (no pot): `credit` returns the coin's part to the hook, which mints only the rest to the vault, and at the end of
  `afterSwap` buys the coin with it from the same pool and burns what it bought (`AutoBurned`). The hook's own swap reaches
  its callbacks on Infinity (v4 skips a hook's calls to itself); they return at once with no fee. A buy that cannot take
  the whole amount reverts the trade (only possible with the pool all but sold out). Indexers see a second pool `Swap`
  with the hook as sender.
- `claimCreator` refuses the creator on a pot coin (`NotCreator`). A hand-off or takeover moves the role and not one unit
  of a pot; on Creator, Repo and Fork the old creator keeps its unpaid creator balance as `legacyOwed`.
- `sweep` pays only platform shares.

## 7. Launch

`LeafFactory.launch(LaunchParams)`: name, symbol, logo, description, socials; `taxBps`; `quote`; `target`; `quoteAmount`
(ERC-20 first buy); `minTokensOut`; `configVersion` (the launch reverts if the config changed since the launcher saw it);
`creator`; `options` (`launchType`, `team`, `maxWalletBps`, `maxBuyBps`, `limitsWindow`, `firstBuyLock`).

Kept from the AMM engine, unchanged in behaviour: first buy (launcher only, same transaction, capped at 5% of supply,
pays the tier, excess refunded, `minTokensOut`); max wallet 0.5-5% and max buy per transaction 0.1-5% for up to 60 minutes;
first-buy lock up to 90 days; ERC-20 quote transfer checks; takeovers and hand-offs.

## 8. Gas

Launch cost is the constraint: HyperEVM's small blocks have a 3M limit, and were 2M recently. See section 12 for numbers.
What brought it down from 2.44M:

- **Clones.** A token is a 45-byte EIP-1167 proxy plus its own data, instead of about 8 KB of code.
- **Metadata in the clone's bytecode**, at 200 gas per byte, instead of storage at 690 gas per byte, in a compact encoding
  (2-byte lengths). The addresses every token shares are immutables of the one implementation.
- **The supply is minted straight into the settlement contract**, for exactly what the positions took. No mint to the
  locker, no transfer, no dust burn.
- **One slot per launch in the locker** (the target). Everything else in `PoolInfo` follows from it, or lives in the hook,
  the token or the vault; `getPool` and `progress` work it out when read.
- **Two slots in the hook, one in the vault** (nothing else for a native Creator launch; no team arrays). The vault's `Coin`
  packs the creator (20 bytes), launch type (1) and tier (2) into one word, with 9 bytes free. The tier adds no write to a
  launch and no cold read to a swap, which reads that word anyway.
- **Gone from the launch path:** the referral registry, tax schedule, invites and the liquidity pot.

A clone costs each token transfer a `DELEGATECALL`: about 2,700 gas the first time in a transaction. `_update` reads its
terms from its own code and touches no extra storage unless the token has a max wallet or a first-buy lock.

The worst case is bounded too, since a launch that only sometimes fits a block is a launch that sometimes fails: all
metadata at its limit, a 10-wallet team, both limits, a lock, and a first buy in an ERC-20.

## 9. What differs from the AMM engine

| Area | AMM | Leaf |
| --- | --- | --- |
| DEX | Infinity only | v4 and Infinity from one source |
| Tax | 1-10%, chosen; schedule of up to 3 levels | five tiers, locked, no schedule |
| Split | 50/30/20 of the trade | 50% of the tier to the coin, 30% to the platform, 20% to the hot wallet; sniper surplus to the platform |
| Fee setups | Creator, Marketing, Holders | the sixteen launch types above |
| Sniper | 99% flat, admin-set | 90% stepping down per second, constant |
| Referral | 2% off the top | dropped |
| Team | invites, EIP-712 acceptance, editable split, up to 10 | 2-10 wallets fixed at launch |
| Pots | holders, buyback, liquidity, all payable to any address by the distributor | per-type rules; spend-only pots never payable to an address |
| Liquidity pot, `addLiquidity` | yes | the Liquidity type, after graduation, into a locked position |
| Token | full ERC-20, metadata in storage | clone, metadata in code |
| Platform wallet | immutable | constructor, rotatable by the admin |
| Pot calls | no replay protection | `potNonce` on `withdrawPot` and `buyback` |
| Claim | also sweeps the platform | pays the claimant only, so a rejecting wallet cannot hold a creator up |
| Creator role on other types | carried a team | attribution only, no money moves |

### Dropped, and why

- **Referral.** 2% of the trade is more than the whole 1.25% tax. Solana has none. Dropping it removes the registry,
  `hookData` trust and a storage read per swap.
- **Tax schedule.** The brief locks the tier at launch.
- **Team invites and split edits.** The team is fixed at launch, as on Solana.
- **Admin-set sniper fee, window and tax range.** Constants now.
- **`unlockTime` for tokens with no lock** returns 0, not the launch time (times live in storage only for tokens that use them).
- **The token's `QuoteAboveToken` constructor check.** Clones have no constructor. The deployer's salt search and the DEX's
  own currency ordering enforce it.

## 10. Guarantees (tested on both builds)

Fee spec section 9, carried over: the vault's claim equals the sum owed per currency, to the unit; no Leaf contract
holds Leaf tokens after a transaction; the locker and hook hold no funds or claims; both locked positions are
unchanged and no other liquidity exists; the price never passes the launch price; the DEX's quoter equals the fill in all
four modes; credited minus paid equals owed per token and role; the fee equals `ceil(rate × gross quote leg)`.

New: the split is exact for every tier, type and swap mode (`platform + hot + coin == fee`); the coin gets 50% and the hot
wallet 20% of the tier and no more in every second of the sniper window, so a self-snipe always loses money; the coin's part never exceeds the fee; paying every role leaves the
vault with exactly nothing; team earnings sum to `teamAccrued`; a pot pays only through its own path; `totalSupply` only
falls, by exactly what was burned; the escrow's account balances sum to `totalHeld` per currency, which it always holds.

## 11. Open risks, for the audit

- **New code.** The v4 build is a port in reverse. The clone, the clone-data encoding and the buyback path are new on
  both builds.
- **Distributor.** It can pay a payout pot to any address within its type's cap, or credit cashback to itself (section 4), and can spend a Buyback pot at a bad price (a
  compromised bot can set a 1-wei minimum and sandwich itself). Bounded by the pots, but not prevented. The pots are far
  bigger than under the old model: 50% of the tier against 0.3125% of the trade, 2 to 9.2 times as much by tier.
  Consider a Safe, per-call caps or an on-chain price bound.
- **The launcher's own trades are cheap.** Whoever holds the coin's part gets 50% of the tier back on its own trades,
  first buy included, so wash volume and a first buy cost half the tier. Flipping the one-way `graduated` flag with a
  round trip on a 1.25% coin costs about 1.27% of the target. `graduated` moves no money on chain, but nothing
  off chain should treat it, or volume, as proof of demand.
- **Max buy and big pots.** In a limits window a Buyback pot can be larger than one transaction may buy. The buy reverts
  `MaxBuyExceeded`, changing nothing, and the bot retries smaller.
- **Admin rotating wallets** redirects future sweeps of the platform and hot shares, unpaid balances included. Use a
  Safe. It can no longer freeze creators: claims do not touch those wallets.
- **Attester and unlinked accounts** (section 4a): a stolen attester key can take unlinked accounts' balances unless its
  links are voided within `linkDelay`. The server must watch `AccountLinked`.
- **Crosschain releases** (section 4b): the bridge order in `data` is not checked on chain.
- **Fee vault code size.** The vault is about 300 bytes under the 24,576-byte limit at `optimizer_runs = 200`.
- **Team wallets cannot rotate.** A lost or compromised team wallet keeps its share for good.
- **Burn's in-swap buy.** Every trade on a Burn coin runs a second, untaxed swap from the hook. It is ordered after the
  trader's own swap and checks, uses only that trade's fee, and nets out inside the trader's lock; but it is new code and
  costs about 20-40k gas a trade. Pool indexers must not count the hook's swap as a trade.
- **Liquidity after graduation.** The extra position makes `LeafLocker.progress` (which models the two launch
  positions only) approximate for that coin once liquidity is added.
- **Treasury wallets.** A Treasury wallet that refuses the native coin cannot be paid: its balance waits until it can. The
  creator chose it; cause wallets are vetted by the admin before listing.
- **Scanners read clones as proxies.** Token-risk tools may flag `is_proxy`. It is not upgradeable, but expect to explain it.
- **The creator-manager takeover** is unchanged and is real power under notice.
- **Tax-free side pools**: anyone can open a plain pool for a Leaf token without the hook.
- **Max wallet** does not see tokens held as ERC-6909 claims; max buy does.
- **Quote tokens** that rebase, pause, blacklist or upgrade after launch. Contained per token and currency. Mainnet ships
  with `unlistedQuotesAllowed = false`.
- **DEX owners**: section 2. A protocol fee changes the pool's cut, not the hook's books, and `quoteLaunchBuy` assumes 0.
- **Arc's gas coin is USDC.** Native USDC has 18 decimals and its ERC-20 face (`0x3600000000000000000000000000000000000000`) has 6, on one balance. Pools pair with the native side, so targets are USD-sized numbers of 18-decimal units. Never list the ERC-20 face as a quote: it would be the same money under a second currency and a third of the decimals. Circle can block an address, which stops native USDC too.
- **Sequencer timestamps** decide the sniper steps and windows. On Robinhood Chain the sequencer sets them.
- **HyperEVM** deploys need big blocks. Launches were measured against bytecode identical to Robinhood's, not on HyperEVM.
- **Team and metadata calldata** on rollups pays for L1 data on top of the L2 gas here, on Robinhood Chain.
- **`_paid` lifetime sums** cannot be cleared: past 2^128 raw units a sweep reverts for that token for good.
- **`LeafRouter` takes any pool key**, Leaf hook or not. It only pulls from `msg.sender`. Reviewed by reading, not tested.
- **The max buy counts per transaction in transient storage.** Forge's default test mode is one long transaction, so its
  test runs isolated.
- **Router encoding.** The Universal Routers on Robinhood Chain and HyperEVM read six-field swap params
  (`minHopPriceX36`). The five-field encoding in the old launchpad's library only works on native pairs, by luck. The front
  end must send `variants/v4/UniversalRouterLib.sol`'s encoding.

## 12. Gas, measured

Launches are the gas each transaction would use against the production DEX bytecode, intrinsic gas, calldata and refunds
included: a local gas script (not part of this repository) simulated by `forge script` against a local anvil, without
`--broadcast`, so nothing was sent. Forge reports the gas limit its search found, which is the gas used times 1.125 or 1.0625; dividing that back
reproduced all eight receipts of the previous version to the unit, on both builds. Nothing measured on a live chain. The AMM engine's
numbers were 2.44M and 2.70M (forge, native), 2.82M (ERC-20 first buy).

| Launch | Uniswap v4 | Infinity |
| --- | --- | --- |
| No first buy | 668,919 | 798,599 |
| With first buy | **862,340** | 1,021,383 |
| With first buy, Buyback type | 828,152 | 970,095 |
| Worst case: all metadata at its limit, 10-wallet team, limits, lock, ERC-20 first buy | **1,892,122** | 2,070,646 |

The worst case on the v4 build uses 63% of HyperEVM's 3M limit, with 37% to spare. The stricter 2.0M target is met with 57% to
spare on an ordinary launch and 5% on the worst case. The fee model cost it about 1,400 gas (the tier travels in
`registerToken`'s calldata and shares a slot already written). The other rows fell only because the test launch's name got shorter.
The limit forge's coarse search settled on for the worst case was 2.13M: enough, but not the minimum. It is under 3M too; a 2M
block would need the real limit checked on the chain. The worst case scales with metadata at about 260 gas per byte (code, calldata, hashing), so lowering the limits buys margin. The limits
match Solana's form (description 1000, socials 256 each). BNB Chain has no small blocks, so the Infinity worst case above 2M
does not matter there.

Re-measured on the 50/30/20 build with the escrow (2026-11-30, `optimizer_runs = 200`), each its own cold transaction
(`forge test --isolate --match-path test/gas/Gas.t.sol -vv`). Swaps through `TestRouter` or `LeafRouter`; the Universal
Router differs a little. The launch table above is the 70/30 build's local gas run and has not been redone; the
rows below supersede its "No first buy" and "With first buy" figures.

| Action | Uniswap v4 | Infinity |
| --- | --- | --- |
| Launch, no first buy | 649,749 | 779,630 |
| Launch, with first buy | 882,778 | 1,042,036 |
| Launch, Crosschain type | 706,299 | 836,180 |
| Buy, exact in | 186,567 | 210,940 |
| Buy, exact in, `LeafRouter` | 176,442 | 200,267 |
| Buy, exact out | 162,548 | 186,599 |
| Sell, exact in | 167,251 | 191,218 |
| Sell, exact in, `LeafRouter` | 162,509 | 186,188 |
| Sell, exact out | 163,417 | 187,261 |
| Buy that graduates | 246,067 | 272,054 |
| Buyback | 206,066 | 229,422 |
| `claimCreator` | 88,884 | 89,338 |
| `sweep`, one token (platform) | 89,856 | 90,310 |
| `sweepHot`, one token | 105,202 | 105,656 |
| `sweep` / `sweepHot`, five tokens | 205,291 / 205,237 | 205,745 / 205,691 |
| `LeafEscrow.settlePerson` | 172,648 | 173,102 |
| `LeafEscrow.link` | 49,788 | 49,788 |
| `LeafEscrow.claimAccount` | 60,553 | 60,553 |

The Elysium fork rehearsal: deploy 20,521,754 gas in 6 transactions; 16
launches 10,364,594; 16 buys + 16 sells (with approvals) 7,665,161; payouts, settles, link, release, credits, buybacks and
both sweeps 3,701,160; the account claim 60,553; graduation 840,468; finish 71,041.
