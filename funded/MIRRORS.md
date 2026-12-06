# LEAF mirrors: runbook

LEAF lives on Solana (a pump.fun mint). Every other chain holds a **mirror** backed 1:1 by LEAF locked on Solana,
moved by **Wormhole NTT** in hub-and-spoke mode:

- **Solana = hub, `locking` mode.** Users' LEAF is locked in the NTT program's custody account. Nothing is ever
  minted on Solana (pump.fun mints have no mint authority, so locking is the only possible mode).
- **EVM chains = spokes, `burning` mode.** `LeafMirror` is minted when LEAF arrives and burned when it leaves. Its
  only minter is that chain's NTT manager, fixed at deploy; it can never exceed 1,000,000,000 LEAF.
- So at every block: `LEAF locked on Solana >= sum of LeafMirror supplies` (equal once no transfer is in flight).

Nothing here has been deployed on any mainnet or devnet. Everything below was rehearsed on local forks only.

## 1. What was checked in NTT's source

Source: `wormhole-foundation/native-token-transfers` at commit `5e56c0a` (2026-10-29), program
`solana/programs/example-native-token-transfers`.

| Question | Finding |
|---|---|
| Lock mode on a mint with **no mint authority** | Works. `instructions/initialize.rs:42-48`: the mint-authority constraint is `args.mode == Mode::Locking \|\| mint.mint_authority.unwrap() == ...`; in locking mode the right side is never evaluated, so a `None` authority is fine. The CLI only checks the authority in burning mode (`cli/src/solana/deploy.ts`, the `if (mode === "burning")` block). |
| **Token-2022** mints | Supported by design. `initialize.rs:94` takes `token_program: Interface<TokenInterface>` (SPL Token or Token-2022), `config.rs:37` stores it, and lock/unlock use `onchain::invoke_transfer_checked` with that program (`transfer.rs:323`, `release_inbound.rs:236`), which also runs **transfer hooks** (extra accounts passed as remaining accounts). |
| Token-2022 **transfer fees** | **Not supported.** `transfer.rs:342-352` (lock path): `if after != before + amount { return Err(NTTError::BadAmountAfterTransfer) }`. A mint with a non-zero TransferFeeConfig cannot be bridged. |
| Decimals | pump.fun mints have 6 decimals; NTT trims to min(8, both sides) = 6 on the wire; LeafMirror has 18. 1 LEAF on Solana = 1e18 wei of LeafMirror, no dust lost from Solana; on the way back an EVM amount with dust below 6 decimals is refused (`TransferAmountHasDust`, tested). |

What pump.fun actually issues: a read-only sample of 95 recent pump.fun program transactions on 2026-12-05 touched 8
pump mints, **all classic SPL Token** (no Token-2022). pump.fun has a Token-2022 create path; mints made that way so
far carry metadata extensions. **Check on launch day** before anything else:

```bash
spl-token display <LEAF_MINT> --url mainnet-beta
# Program: TokenkegQ... (classic)      -> fine
# Program: TokenzQdB... (Token-2022):
#   Extensions: MetadataPointer, TokenMetadata          -> fine
#   TransferFeeConfig with a non-zero fee               -> NTT lock mode fails: use the LayerZero OFT adapter instead
#   TransferHook                                        -> works, but the hook program's accounts must be passed
```

## 2. What our own NTT program costs on Solana

Each NTT deployment is its own copy of the program (its own program id, its own upgrade authority).

- Program size, measured: `cargo build-sbf --features mainnet` of the commit above = **852,568 bytes**
  (built with platform tools v1.53; NTT's verifiable build pins Solana 1.18.26, so expect a few % either way).
- Rent (read from mainnet with `solana rent`, 2026-12-05):
  - program data account (852,568 + 45 bytes header): **4.33 SOL**, locked for as long as the program exists
    (recoverable only by closing the program)
  - the deploy **buffer** needs the same 4.33 SOL during the upload; it is refunded when the deploy completes.
    Budget **≈ 8.7 SOL in the wallet**, of which ≈ 4.33 SOL stays locked
  - if the program is allocated at 2x for upgrade headroom (`--max-len 1705181`): 8.66 SOL locked
  - config, rate-limit, custody token account, transceiver, LUT: about 0.02-0.05 SOL
  - transaction fees for ~1,000 upload transactions: about 0.01 SOL plus priority fees
- Every later program upgrade again needs a temporary buffer of the same size (refunded).

## 3. Exact steps (hub on Solana, NOT run)

Needs: Solana CLI, `ntt` CLI (`curl -fsSL https://raw.githubusercontent.com/wormhole-foundation/native-token-transfers/main/cli/install.sh | bash`),
a payer keypair with ~9 SOL, the LEAF mint.

```bash
ntt new leaf-ntt && cd leaf-ntt
ntt init Mainnet

# program keypair whose address starts with "ntt" (any vanity works)
solana-keygen grind --starts-with ntt:1

# Solana hub, locking mode (no mint authority needed)
ntt add-chain Solana --latest --mode locking --token <LEAF_MINT> \
    --payer <payer-keypair.json> --program-key ntt<...>.json

# EVM spokes: our script deploys them (LeafMirror needs its minter fixed at deploy), see DEPLOY.md.
# Tell the Solana hub about each spoke (manager and transceiver addresses from the spoke deploy):
ntt manual set-peer Base <SPOKE_MANAGER> --chain Solana --payer <payer-keypair.json>
ntt manual set-transceiver-peer Base <SPOKE_TRANSCEIVER> --chain Solana --payer <payer-keypair.json>
#   (check `ntt manual set-peer --help` for the decimals / inbound-limit arguments of the CLI version you install)

# Hub rate limits (whole LEAF per 24 h) live in deployment.json; after editing:
ntt push --payer <payer-keypair.json>

ntt status
```

On the EVM side, `script/DeploySpoke.s.sol` already does what `add-chain` does for an EVM chain (token, manager in
burning mode, transceiver, threshold 1, outbound limit, ownership to the owner) and, given the hub's program id and
emitter account, registers the peer; `script/RegisterHub.s.sol` registers or updates it later.
Spoke peer values: `HUB_MANAGER` = the Solana program id as bytes32, `HUB_TRANSCEIVER` = the program's Wormhole
emitter PDA as bytes32 (`ntt status` prints both), `HUB_CHAIN` = 1, `HUB_DECIMALS` = 6.

## 4. Chains

| Chain | Wormhole core (checked on chain: `chainId()`) | Wormhole id | Pools |
|---|---|---|---|
| Ethereum | 0x98f3c9e6E3fAce36bAAd05FE09d375Ef1464288B | 2 | Uniswap v4 |
| BNB Chain | 0x98f3c9e6E3fAce36bAAd05FE09d375Ef1464288B | 4 | PancakeSwap Infinity CL |
| Avalanche | 0x54a8e5f9c4CbA08F9943965859F6c34eAF03E26c | 6 | Uniswap v4 |
| Arbitrum | 0xa5f208e072434bC67592E4C49C1B991BA79BCA46 | 23 | Uniswap v4 |
| Base | 0xbebdb6C8ddC678FfA9f8748f85C815C556Dd8ac6 | 30 | Uniswap v4 |
| Monad | 0x194B123c5E96B9b2E49763619985790Dc241CAC0 | 48 | Uniswap v4 |
| MegaETH | 0xaBf89de706B583424328B54dD05a8fC986750Da8 | 64 | Uniswap v4 |
| Robinhood Chain | 0x141fBa8AD5D61bdaB45A047cF60b5Ad9784987FB | 72 | Uniswap v4 |
| X Layer | none listed by Wormhole (2026-12-05) | - | no mirror yet |
| Arc | testnet only | - | no mirror yet |
| Elysium | none (no Wormhole) | - | no mirror; a Hyperlane warp route later, or none |

Wormhole notes that a listed core contract does not by itself mean the guardians watch that chain: confirm each
chain on Wormhole's Supported Networks page before deploying a spoke there.

## 5. Open questions

1. **LEAF's mint program** (classic vs Token-2022, and if Token-2022 which extensions) decides NTT vs the LayerZero
   OFT adapter fallback. Check with `spl-token display` the minute the mint exists.
2. **Elysium, X Layer, Arc**: no Wormhole mainnet. No mirror there until a Hyperlane warp route (Elysium) or
   Wormhole support appears. The 1B cap is unaffected: a chain without a mirror simply has no LEAF.
3. **Who owns the NTT programs**: the Solana upgrade authority and the EVM managers' owner should be the treasury
   multisig, not a hot key. NTT managers are upgradeable proxies; the owner can upgrade them. That is a trust
   assumption to state publicly.
4. **Rate limits**: proposed start 1,000,000 LEAF/day outbound per spoke, 2,000,000 LEAF/day inbound; NTT queues
   (does not drop) transfers above the limit for 24 h.
5. **Reserves page**: `LEAF locked in the Solana custody account` vs `sum(LeafMirror.totalSupply())` per chain,
   read at fixed blocks; transfers in flight make the locked side briefly larger, never smaller.

## 6. What was rehearsed (forks only)

- `test/fork/SpokeRoundTrip.fork.t.sol` (Base fork, Wormhole's own guardian simulator from NTT's test helpers):
  inbound message mints, outbound burns and unlocks on the hub, replay refused, outbound limit reverts or queues,
  inbound over the limit queues and completes after 24 h, the cap holds even against a hub that misbehaves,
  dust refused, the deployer keeps no power, NTT's release bytecode fits the 24,576-byte limit.
- `script/rehearse.sh base|bsc`: the deploy scripts broadcast against an anvil fork; writes
  `deployments/rehearsal/` (not committed).
