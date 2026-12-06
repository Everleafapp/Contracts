# Leaf Vault

A smart-contract wallet whose only key is a tree of one-time, hash-based signatures. No elliptic-curve key controls
it, so a future quantum computer that can recover private keys from public keys gains nothing against it.
**Every leaf signs once.**

> **Beta, unaudited.** This code has not had an external audit yet. Use small amounts only: we recommend keeping no
> more than the equivalent of **$500 per vault** until an audit is published. See [Threat model](#threat-model).

- `src/LeafVerifier.sol`: WOTS+ over keccak256 and the Merkle path check (a library, pure functions).
- `src/LeafVault.sol`: the wallet. Holds the native coin, ERC-20, ERC-721 and ERC-1155 tokens. No owner, no admin, no
  upgrade.
- `src/LeafVaultFactory.sol`: deploys vaults as ERC-1167 clones at addresses known before deployment.
- `model/leaf.py`: the Python reference model; `test/vectors/*.json` are generated from it.
- `js/`: a dependency-free JavaScript signer (ESM) that matches the vectors.

Parameters and their gas costs: [GAS.md](GAS.md). Deployment: [DEPLOY.md](DEPLOY.md).

**Deployed** on 12 chains at the same addresses (CREATE2, one build): `LeafVaultFactory`
`0x8a59Bf08A900Cc93e2df97A2Ed43490f5aB96DaF`, `LeafVault` implementation `0x8B65aa7b631596c528a4B5f9eCeda4bd5Ba7E604`.
Per-chain records are in [deployments/](deployments/); the table with Sourcify links is in the
[top-level README](../README.md#deployments).

## How it works

A vault stores one 32-byte Merkle root. Each of the tree's 4,096 leaves is the public key of a WOTS+ one-time
signature. To spend, the owner's app signs a batch of calls with the next unused leaf and attaches the leaf's
authentication path. The vault recomputes the leaf from the signature, hashes it up to the root, compares, marks the
leaf used, and runs the calls.

- **One leaf, one signature.** A WOTS+ key that signs two different messages leaks enough to forge a third. The vault
  refuses any leaf below its counter (`nextLeaf`), and the app must never sign twice with one leaf (see
  [Key handling](#key-handling)).
- **Skip forward.** Any unused leaf above the counter may sign; the counter then jumps past it. After restoring from a
  seed, the app skips a safety gap of leaves it might have signed before.
- **Reserved leaves.** The last 16 leaves (4080 to 4095) can only sign calls to the vault's own `setRoot`,
  `setGuardian` and `cancelRecovery`, without value. They keep the vault manageable even when the normal leaves run out
  or leak. They have their own counter (`nextReserved`), so using one does not burn normal leaves.
- **Regrow.** `setRoot` installs a fresh tree; the vault's epoch goes up by one and both counters restart. Keys are
  bound to their epoch, so a signature made for an older tree never verifies again, even if that old root were
  installed a second time.
- **Relayers.** Every EVM transaction still needs a gas-paying sender with an ordinary key. Anyone can submit a signed
  batch; the vault repays that sender's gas in the native coin, never more than the `maxRelayFee` the owner signed. The
  relayer's key only ever holds gas money. Nobody is locked in: you can relay your own batches.
- **Guardian (optional, off by default).** A second tree, for example a paper backup, that can propose a new main root.
  The proposal can be installed by anyone after **7 days**, unless the main tree cancels it first (`cancelRecovery`,
  `setGuardian` or `setRoot` all cancel). Recovery without any curve key.
- **Counterfactual.** The vault address follows from `(firstRoot, salt)`. Funds can be sent to it before it exists; the
  first spend deploys it (`deployAndExecute`) and anyone may deploy it early: the address fixes the root, so a third
  party can only create exactly the vault its owner expects.

## Scheme

All parameters are fixed: n = 32 bytes, w = 16, 67 chains (64 message digits, 3 checksum digits), tree height 12.

**Tweakable hash.** Every hash is `H(pubSeed, adrs, data) = keccak256(pubSeed || adrs || data)` where `adrs` is one
32-byte big-endian word:

```
adrs = type << 248 | kind << 240 | epoch << 208 | a << 176 | b << 160 | c << 144
  type 0  chain step   a = leaf, b = chain (0..66), c = step (0..14)
  type 1  leaf         a = leaf                      data = the 67 chain ends
  type 2  tree node    a = node index at its height, b = height (1..12)     data = left || right
  kind    0 = main tree, 1 = guardian tree
  epoch   the tree's number (main: the vault's epoch; guardian: the guardian epoch)
```

**Keys from a 32-byte seed.** The labels are fixed forever:

```
pubSeed  = keccak256(seed || "everleaf/leafvault/v1/pubseed")            (also the factory salt)
leafKey  = keccak256(seed || "everleaf/leafvault/v1/<tree>/<leaf>")      tree = "<epoch>" main, "g<epoch>" guardian
sk_i     = keccak256(leafKey || uint256(i))                              i = 0..66
```

A 24-word recovery phrase carries exactly 32 bytes of entropy; apps use that entropy as the seed. One seed belongs to
one vault: the labels do not include the vault, so the same seed must not back two vaults.

**Signing.** The 32-byte digest is split into 64 base-16 digits (high nibble first), followed by the 3 base-16 digits of
the checksum `sum(15 - digit)`. Signature value i is chain i walked `digit_i` steps from `sk_i`. The leaf is
`H(pubSeed, adrs(type 1), pk_0 || ... || pk_66)` where `pk_i` is chain i walked to step 15.

**Digests.**

```
callHash   = keccak256(abi.encode(keccak256("everleaf/leafvault/v1/call"), target, value, keccak256(data)))
callsHash  = keccak256(callHash_0 || callHash_1 || ...)
execute    = keccak256(abi.encode(keccak256("everleaf/leafvault/v1/execute"),
                                  chainId, vault, epoch, leafIndex, callsHash, maxRelayFee, deadline))
recover    = keccak256(abi.encode(keccak256("everleaf/leafvault/v1/recover"),
                                  chainId, vault, guardianEpoch, leafIndex, newRoot, maxRelayFee, deadline))
```

The chain id and the vault address stop a signature from being replayed on another chain or another vault; the epoch
and leaf index stop it from being replayed on the same vault.

A guardian tree is built for `guardianEpoch() + 1` (the epoch `setGuardian` will assign); a regrown tree for
`epoch() + 1`; a tree proposed by the guardian also for `epoch() + 1`.

## Contracts

`LeafVault`

| Function | Who | What |
|---|---|---|
| `execute(bytes32[67] sig, uint256 leafIndex, bytes32[12] authPath, Call[] calls, uint256 maxRelayFee, uint256 deadline)` | anyone (relayer) | Run a batch signed by a main-tree leaf; repay the caller's gas, capped |
| `proposeRecovery(bytes32[67] sig, uint256 leafIndex, bytes32[12] authPath, bytes32 newRoot, uint256 maxRelayFee, uint256 deadline)` | anyone | A guardian-tree leaf proposes a new main root; starts the 7-day delay |
| `executeRecovery()` | anyone | Install the proposed root after the delay |
| `setRoot(bytes32)`, `setGuardian(bytes32)`, `cancelRecovery()` | the vault itself, inside a signed batch | Regrow, set or remove the guardian, cancel a recovery |
| `executeDigest(...)`, `recoverDigest(...)`, `hashCalls(...)` | view | The digests to sign |

`Call` is `(address target, uint256 value, bytes data)`. Calls run in order; if one reverts, the whole batch reverts.

`LeafVaultFactory`: `predict(firstRoot, salt)`, `deploy(firstRoot, salt)` (idempotent), `deployAndExecute(firstRoot,
salt, ...execute arguments)`, `isVault(address)`, `implementation()`.

**Events** (ABI in `abi/`):

```
LeafVaultFactory  VaultCreated(address indexed vault, bytes32 indexed firstRoot, bytes32 salt)
LeafVault         Executed(uint32 indexed epoch, uint256 indexed leafIndex, address indexed relayer, bytes32 digest, uint256 callCount, uint256 relayFee)
LeafVault         RootRotated(bytes32 indexed oldRoot, bytes32 indexed newRoot, uint32 epoch, bool byGuardian)
LeafVault         GuardianSet(bytes32 indexed guardianRoot, uint32 guardianEpoch)
LeafVault         GuardianProposed(bytes32 indexed newRoot, uint64 readyAt, uint256 guardianLeafIndex, address indexed relayer, uint256 relayFee)
LeafVault         GuardianExecuted(bytes32 indexed newRoot, uint32 epoch)
LeafVault         GuardianCancelled(bytes32 indexed pendingRoot)
```

Vault events come from each vault's own address. An indexer should only trust them from addresses the factory
created (`VaultCreated` or `isVault`).

## Threat model

**What the vault protects against**

- **A quantum computer that breaks elliptic curves.** Shor's algorithm would recover secp256k1 private keys from
  public keys. The vault has no such key: its signatures rest on keccak256 alone. For hash functions the known quantum
  speed-up (Grover) roughly halves the security level: about 128-bit against quantum attackers at n = 32. This is
  **quantum-resistant**, not "quantum-proof": it rests on keccak256 behaving as a good hash function, as every
  Ethereum contract already does.
- **Replay** across chains, vaults, epochs and leaves (the digest binds all of them), **tampering** with the calls,
  fee or deadline (any change gives another digest), **reuse** of a spent leaf (the counters), and **reentrancy**
  (`execute`, `proposeRecovery` and `executeRecovery` share one guard, the self-only setters run only inside a guarded
  batch, and the leaf is marked used before any call).
- **A relayer** can only submit exactly what was signed, take at most the signed fee, or not submit at all. A relayer
  that copies a signed batch from the mempool only redirects the capped gas refund to itself.

**What it does not protect against**

- **The chain itself.** Elysium, BNB Chain and every other EVM chain still use elliptic-curve signatures for
  validators, bridges and the accounts that pay gas. A vault is as safe as the chain it lives on. Today no quantum
  computer can break these keys; published estimates for secp256k1 need on the order of a thousand error-corrected
  logical qubits, far beyond current machines.
- **Leaf reuse by the owner's software.** Signing two different messages with one leaf leaks key material. A
  transaction that reverts or is never mined has still published its signature. The contract cannot see signatures
  that never reached it; the app must follow the rules below.
- **A stolen seed.** Whoever holds the seed holds the vault. The guardian can take the vault back after 7 days, but a
  thief holding the main seed can cancel the recovery: the guardian protects against loss, not against theft of the
  main seed.
- **Calls you sign.** The vault runs whatever the signed batch says. Approvals given to a malicious contract are
  dangerous here as anywhere.
- **Bugs.** The code is unaudited. Tests are extensive (below) but are not an audit.

**Known limits**

- A vault sends tokens like any contract wallet, but it cannot produce ERC-1271 signatures (off-chain "permit"
  approvals): signing arbitrary messages off-chain would spend leaves outside the counter's view.
- Contracts that send native coin with a 2,300-gas stipend (`transfer`/`send`) may fail to pay a clone wallet, because
  the clone must load its implementation; senders that use `call` work.
- A vault transaction costs roughly 180,000 to 250,000 gas (see GAS.md): fine on low-fee chains, costly on Ethereum
  mainnet.
- After 4,080 normal signatures the tree must be regrown (16 reserved leaves remain for that).

## Key handling

Rules every signer must follow (the reference signer in `js/` is stateless; the app keeps the ledger):

1. **Write ahead.** Record "leaf N used" durably (disk and keychain) **before** a signature made with leaf N is shown
   to anything: a relayer, a log, the clipboard.
2. **Never sign twice with one leaf**, even if the first signature was never sent. If a transaction fails, either
   resubmit the exact same signed batch or sign the new batch with a new leaf.
3. **Restoring from a seed:** read `nextLeaf()` and `nextReserved()` from the chain and skip at least 32 leaves past
   them before signing.
4. **One device per tree.** A second device gets its own tree through a regrow.
5. **Seeds stay on the device** (for example in the macOS Keychain) or on paper. No web page should ever see one.

## Building and testing

Requires [Foundry](https://getfoundry.sh) (forge, anvil), Python 3.9+ with `pycryptodome`, Node 18+.

```sh
git submodule update --init vault/lib/forge-std vault/lib/openzeppelin-contracts   # from the repository root
forge build
forge test                                             # unit, attack, fuzz (1,000 runs), invariants, vectors, gas
FOUNDRY_PROFILE=deep forge test                        # fuzz 100,000 runs, deeper invariants
LEAF_DIFF=true FOUNDRY_PROFILE=diff forge test --match-contract Differential   # against model/leaf.py via ffi
node --test js/test.mjs                                # JS signer vs the vectors (FULL=1: full 4,096-leaf tree)
python3 model/leaf.py vectors test/vectors             # regenerate the vectors (about a minute)
script/rehearse.sh elysium                             # fork rehearsal (also: bsc)
```

What the suites cover:

- **Vectors:** the Solidity verifier, the Solidity test signer, the Python model and the JS signer agree byte for byte,
  including a signature from a full 4,096-leaf tree executed by a real vault.
- **Attacks:** reused leaves, wrong chain id, replay across vaults, tampered calls, fee, deadline, signature and path,
  the chain-advance forgery the checksum exists to stop, reserved-leaf misuse, guardian timelock bypass, reentrancy from
  call targets and from the relayer refund, fee gouging.
- **Invariants:** leaf counters only move forward; no reused leaf is ever accepted; funds only move with a valid
  signature (balance = deposits − signed transfers − refunds); the refund never exceeds its cap; honest batches are
  always accepted.
- **Fork rehearsal** on Elysium and BNB Chain: deploy the factory, deposit to a counterfactual vault, first spend,
  native and ERC-20 transfers, skip-forward, guardian, regrow, guardian recovery, all relayed by a separate account
  (`script/rehearse.sh` writes its records to `deployments/rehearsal/`, which is not committed).

## Licence

MIT. See [LICENSE](LICENSE).
