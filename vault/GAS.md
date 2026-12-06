# Gas study and the chosen parameters

**Chosen: WOTS+ over keccak256 with n = 32 bytes and Winternitz w = 16 (67 chains of 15 steps), Merkle tree height
12 (4,096 leaves, the last 16 reserved).** A native transfer from a deployed vault costs about **182,000 to 190,000 gas
all in** (base fee, calldata, signature check, Merkle path, the transfer and the relayer refund), and at most about
250,000 gas for the least favourable digest. The target was under 350,000.

Everything below was measured, not estimated, unless a row says otherwise. Compiler: solc 0.8.26, optimizer 200 runs,
EVM cancun.

## 1. What a signature costs

WOTS+ verification walks every chain from the signed digit to its end, so the work depends on the digest:
for w = 16 the verifier hashes `sum(15 - digit)` times over 67 chains, about 510 hashes for a random digest, 45 at
best, 990 at worst.

Calibration (`test/gas/Step.t.sol`, production verifier): **124 gas per chain step** (one 96-byte keccak plus the loop),
about 30,000 gas of fixed work per signature (checksum, 67 chain starts, leaf compression, external-call overhead),
and about 2,900 gas for the 12-level Merkle path.

## 2. Winternitz parameter (n = 32): the production verifier built three ways

`script/gas-variants.py` rewrites the constants of `src/LeafVerifier.sol` for w = 4 and w = 256
(`test/gas/variants/`); the same code then runs over real calldata in `test/gas/Gas.t.sol` (`test_gas_realVariants`,
32 random digests and leaves each, the signature checked against an independently computed root every time).

| w | chains | verify gas (leaf + 12-level path) mean / min / max | signature + path calldata | calldata gas (16/4 per byte) | verify + calldata, mean |
|---|---|---|---|---|---|
| 4 | 133 | 82,952 / 73,790 / 92,696 | 4,640 bytes | 74,033 | ~157,000 |
| **16** | **67** | **99,720 / 87,961 / 108,777** | **2,528 bytes** | **40,335** | **~140,000** |
| 256 | 34 | 585,392 / 499,182 / 656,684 | 1,472 bytes | 23,480 | ~609,000 |

- w = 256 fails the target on its own (and its worst case, 34 × 255 steps, is over 1,000,000 gas).
- w = 4 hashes less but sends twice the calldata; it loses to w = 16 by about 17,000 gas a transaction, and more on any
  chain that prices calldata higher (EIP-7623 floor pricing, rollups).
- w = 16 is the cheapest all in, and its worst case (990 steps, about 150,000 gas for verification) still fits.

## 3. Hash size: n = 32 or truncated n = 24

Measured with the parameterised model `test/gas/ParamWots.sol` (`test_gas_paramStudy`, same construction with every
value truncated to n bytes and the signature packed at n bytes a value). The model carries more overhead per call than
the production verifier, so compare rows of this table with each other only.

| n | w | chains | verify gas mean (model) | signature + path calldata | calldata gas |
|---|---|---|---|---|---|
| 32 | 16 | 67 | 142,419 | 2,528 bytes | 40,335 |
| 24 | 16 | 51 | 115,393 | 1,512 bytes | 24,129 |
| 32 | 256 | 34 | 672,755 | 1,472 bytes | 23,480 |
| 24 | 256 | 26 | 518,691 | 912 bytes | 14,550 |

Truncating to 24 bytes would save about 27,000 gas of hashing plus 16,000 of calldata: roughly 43,000 gas, a fifth of
a transfer. **We keep n = 32.** Reasons:

1. **Security margin.** With n = 24 a generic quantum attack (Grover) on the one-wayness of a chain costs about 2^96
   instead of 2^128. 2^96 is still far out of reach, and SPHINCS+-192 makes the same choice (NIST level 3), so n = 24 is
   defensible on its own.
2. **Message collisions.** The signed digest would be cut to 192 bits. A party that builds the batch for the user (a
   dApp, a compromised front end) could search for two batches with the same digest, one harmless, one draining, with
   about 2^96 classical work (or about 2^64 quantum with large quantum memory). Closing that needs a randomised message
   hash (SPHINCS+'s R value): more code and more calldata, eating part of the saving.
3. **Cost.** On the chains the vault launches on, 43,000 gas is a fraction of a cent: at the rehearsal gas prices it is
   0.0000215 HYPE on Elysium and 0.00000215 BNB on BNB Chain.
4. **Simplicity.** Full keccak words need no masking anywhere (verifier, signers, tests), which is less to get wrong in
   unaudited code.

## 4. The whole transaction: fork receipts

Real receipts from `script/rehearse.sh` (anvil forks, relayed by a separate account, `deployments/rehearsal/*.json`).
Gas used includes the 21,000 base fee and calldata. Costs are at the live gas price read from each chain at the time
(Elysium 0.5003 gwei, BNB Chain 0.05 gwei).

| Action | Elysium gas | Elysium cost (HYPE) | BNB Chain gas | BNB Chain cost (BNB) |
|---|---|---|---|---|
| First spend: deploy the counterfactual vault + native transfer | 342,187 | 0.000171 | 345,871 | 0.0000173 |
| Native transfer | 188,105 | 0.0000941 | 182,513 | 0.0000091 |
| ERC-20 transfer | 215,846 | 0.000108 | 219,532 | 0.0000110 |
| Native transfer after skipping forward 7 leaves | 189,891 | 0.0000950 | 184,287 | 0.0000092 |
| Set a guardian (reserved leaf) | 209,187 | 0.000105 | 209,187 | 0.0000105 |
| Regrow: new tree (reserved leaf) | 187,088 | 0.0000936 | 188,912 | 0.0000094 |
| Guardian proposes a new root | 206,720 | 0.000103 | 208,580 | 0.0000104 |
| Install the recovered root after 7 days | 38,884 | 0.0000194 | 38,884 | 0.0000019 |
| Wrap BNB into WBNB (one call with value) | n/a | n/a | 216,006 | 0.0000108 |

Spread between transfers (182,000 to 190,000) is the digest: some digests need more chain steps than others. The worst
possible digest adds about 60,000 gas to the mean. The first spend is a transfer plus about 155,000 gas of deployment
(clone, initialisation, registry entry), paid once per vault.

For comparison: a plain native transfer from an ordinary wallet is 21,000 gas, an ERC-20 transfer about 50,000. A
vault transaction is roughly 4 to 9 times that, as expected for hash-based signatures. That is why vaults launch on
low-fee chains first.

## 5. Relayer refund accuracy

The vault repays `min(gas it measured + 33,000 + 16 × calldata bytes, signed cap) × tx.gasprice`. The constant covers
what the vault cannot measure from inside (base fee, the clone's delegatecall, the refund transfer and the event) and
was calibrated on the fork receipts. Every signed transaction of both rehearsals was repaid within 0.75% of its real
cost (deploy-and-execute +0.15%, plain transfers +0.4%, ERC-20 +0.74%, guardian proposal −0.43%); the 16 gas a byte
calldata term counts zero bytes high, which is where the small surplus comes from. The refund never exceeds the signed
`maxRelayFee`. `executeRecovery` takes no signature and pays no refund (about 39,000 gas, anyone may send it).

A relayer whose address runs code when paid (for example an EIP-7702 delegated account) pays for that code itself.

## 6. Reproduce

```sh
forge test --match-contract "GasStudyTest|GasVaultTest|StepTest" -vv   # sections 1 to 3
python3 script/gas-variants.py                                          # regenerate the w = 4 / 256 variants
script/rehearse.sh elysium && script/rehearse.sh bsc                    # section 4 and 5 (needs anvil, node 18+)
```
