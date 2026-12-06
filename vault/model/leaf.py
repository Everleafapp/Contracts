#!/usr/bin/env python3
"""Leaf Vault reference model: WOTS+ one-time signatures over keccak256 under a Merkle tree.

Written from the specification (README "Scheme"), not from the Solidity. The contracts, the JS signer in js/ and the
Solidity test signer must all agree with this file; test/vectors/*.json are generated from it.

Parameters: n = 32 bytes, Winternitz w = 16 (64 message digits + 3 checksum digits = 67 chains), tree height 12
(4,096 leaves, the last 16 reserved for regrow and guardian actions).

Tweakable hash (every hash in the scheme, n = 32 so no truncation):
    H(pubSeed, adrs, data) = keccak256(pubSeed || adrs || data)       adrs is one 32-byte big-endian word:
    adrs = type << 248 | kind << 240 | epoch << 208 | a << 176 | b << 160 | c << 144
        type 0 chain step: a = leaf, b = chain (0..66), c = step (0..14)
        type 1 leaf (compress the 67 chain ends): a = leaf
        type 2 tree node: a = node index at its height, b = height (1..12)
    kind 0 = main tree, 1 = guardian tree; epoch = the tree's number (main: vault epoch, guardian: guardian epoch).

Key derivation from a 32-byte seed (labels are fixed forever):
    pubSeed = keccak256(seed || "everleaf/leafvault/v1/pubseed")
    leafKey = keccak256(seed || "everleaf/leafvault/v1/<tree>/<leaf>")   tree = "<epoch>" (main) or "g<epoch>" (guardian)
    sk_i    = keccak256(leafKey || uint256(i))

Message digests are 32 bytes; see exec_digest / recover_digest.

ffi commands (each prints one 0x-prefixed ABI-encoded hex string):
    leaf      <seed> <pubSeed> <kind> <epoch> <leaf>                   -> bytes32 leaf
    sign      <seed> <pubSeed> <kind> <epoch> <leaf> <digest>          -> bytes32[67] sig
    verify    <pubSeed> <kind> <epoch> <leaf> <digest> <sig 67 words>   -> bytes32 leaf (the leaf the sig recovers)
    sparse    <seed> <pubSeed> <kind> <epoch> <leaf>                   -> bytes32 root, bytes32[12] path
              (a test tree: the real leaf at <leaf>, filler leaves elsewhere)
    root      <leaf> <leafIndex> <pubSeed> <kind> <epoch> <path 12 words> -> bytes32 root
    execdigest <chainId> <vault> <epoch> <leafIndex> <callsHash> <maxRelayFee> <deadline> -> bytes32
    recoverdigest <chainId> <vault> <gEpoch> <leafIndex> <newRoot> <maxRelayFee> <deadline> -> bytes32
    callshash <n> then n x (<target> <value> <data hex>)              -> bytes32
    pubseed   <seed>                                                  -> bytes32
Other commands:
    vectors <outdir>   write test/vectors/*.json (builds one full 4,096-leaf tree: about a minute)
"""
import json
import os
import sys

try:
    from Crypto.Hash import keccak as _keccak_mod

    def keccak(data: bytes) -> bytes:
        return _keccak_mod.new(data=data, digest_bits=256).digest()
except ImportError:  # pragma: no cover
    from eth_hash.auto import keccak as _eth_keccak

    def keccak(data: bytes) -> bytes:
        return _eth_keccak(data)

N = 32
W = 16
LOG_W = 4
LEN1 = 64
LEN2 = 3
LEN = LEN1 + LEN2
HEIGHT = 12
LEAVES = 1 << HEIGHT
RESERVED = 16
RESERVED_START = LEAVES - RESERVED

KIND_MAIN = 0
KIND_GUARDIAN = 1

T_CHAIN, T_LEAF, T_NODE = 0, 1, 2

LABEL_PREFIX = "everleaf/leafvault/v1/"


def u256(x: int) -> bytes:
    return x.to_bytes(32, "big")


def adrs(t: int, kind: int, epoch: int, a: int = 0, b: int = 0, c: int = 0) -> bytes:
    assert 0 <= epoch < 2**32 and 0 <= a < 2**32 and 0 <= b < 2**16 and 0 <= c < 2**16
    return u256(t << 248 | kind << 240 | epoch << 208 | a << 176 | b << 160 | c << 144)


def th(pub_seed: bytes, ad: bytes, *data: bytes) -> bytes:
    return keccak(pub_seed + ad + b"".join(data))


# ----------------------------------------------------------------------------------------------- keys

def tree_label(kind: int, epoch: int) -> str:
    return str(epoch) if kind == KIND_MAIN else "g" + str(epoch)


def pub_seed_of(seed: bytes) -> bytes:
    assert len(seed) == 32
    return keccak(seed + (LABEL_PREFIX + "pubseed").encode())


def leaf_key(seed: bytes, kind: int, epoch: int, leaf: int) -> bytes:
    assert len(seed) == 32 and 0 <= leaf < LEAVES
    return keccak(seed + (LABEL_PREFIX + tree_label(kind, epoch) + "/" + str(leaf)).encode())


def chain_secrets(seed: bytes, kind: int, epoch: int, leaf: int):
    lk = leaf_key(seed, kind, epoch, leaf)
    return [keccak(lk + u256(i)) for i in range(LEN)]


def chain(x: bytes, start: int, steps: int, pub_seed: bytes, kind: int, epoch: int, leaf: int, i: int) -> bytes:
    for s in range(start, start + steps):
        x = th(pub_seed, adrs(T_CHAIN, kind, epoch, leaf, i, s), x)
    return x


def digits(digest: bytes):
    assert len(digest) == 32
    d = []
    for byte in digest:
        d.append(byte >> 4)
        d.append(byte & 15)
    csum = sum(W - 1 - x for x in d)
    d += [(csum >> 8) & 15, (csum >> 4) & 15, csum & 15]
    assert len(d) == LEN
    return d


def compress_leaf(pks, pub_seed: bytes, kind: int, epoch: int, leaf: int) -> bytes:
    return th(pub_seed, adrs(T_LEAF, kind, epoch, leaf), *pks)


def wots_leaf(seed: bytes, pub_seed: bytes, kind: int, epoch: int, leaf: int) -> bytes:
    sks = chain_secrets(seed, kind, epoch, leaf)
    pks = [chain(sks[i], 0, W - 1, pub_seed, kind, epoch, leaf, i) for i in range(LEN)]
    return compress_leaf(pks, pub_seed, kind, epoch, leaf)


def sign(seed: bytes, pub_seed: bytes, kind: int, epoch: int, leaf: int, digest: bytes):
    sks = chain_secrets(seed, kind, epoch, leaf)
    return [chain(sks[i], 0, d, pub_seed, kind, epoch, leaf, i) for i, d in enumerate(digits(digest))]


def leaf_from_sig(sig, pub_seed: bytes, kind: int, epoch: int, leaf: int, digest: bytes) -> bytes:
    assert len(sig) == LEN
    pks = [chain(sig[i], d, W - 1 - d, pub_seed, kind, epoch, leaf, i) for i, d in enumerate(digits(digest))]
    return compress_leaf(pks, pub_seed, kind, epoch, leaf)


# ----------------------------------------------------------------------------------------------- tree

def node(left: bytes, right: bytes, pub_seed: bytes, kind: int, epoch: int, height: int, index: int) -> bytes:
    return th(pub_seed, adrs(T_NODE, kind, epoch, index, height), left, right)


def build_tree(leaves, pub_seed: bytes, kind: int, epoch: int):
    """Returns levels[0] = leaves ... levels[HEIGHT] = [root]."""
    assert len(leaves) == LEAVES
    levels = [list(leaves)]
    for h in range(1, HEIGHT + 1):
        prev = levels[-1]
        levels.append([node(prev[2 * j], prev[2 * j + 1], pub_seed, kind, epoch, h, j) for j in range(len(prev) // 2)])
    return levels


def auth_path(levels, leaf: int):
    return [levels[h][(leaf >> h) ^ 1] for h in range(HEIGHT)]


def root_from_path(leaf_hash: bytes, leaf: int, path, pub_seed: bytes, kind: int, epoch: int) -> bytes:
    assert len(path) == HEIGHT and 0 <= leaf < LEAVES
    x = leaf_hash
    for h in range(HEIGHT):
        sib = path[h]
        if (leaf >> h) & 1:
            x = node(sib, x, pub_seed, kind, epoch, h + 1, leaf >> (h + 1))
        else:
            x = node(x, sib, pub_seed, kind, epoch, h + 1, leaf >> (h + 1))
    return x


def full_leaves(seed: bytes, pub_seed: bytes, kind: int, epoch: int):
    return [wots_leaf(seed, pub_seed, kind, epoch, i) for i in range(LEAVES)]


def filler(i: int) -> bytes:
    """Test-only stand-in for a leaf nobody holds a key for."""
    return keccak(b"everleaf/test-filler" + u256(i))


def sparse_tree(seed: bytes, pub_seed: bytes, kind: int, epoch: int, real):
    leaves = [filler(i) for i in range(LEAVES)]
    for i in real:
        leaves[i] = wots_leaf(seed, pub_seed, kind, epoch, i)
    return build_tree(leaves, pub_seed, kind, epoch)


# ----------------------------------------------------------------------------------------------- digests

def tag(s: str) -> bytes:
    return keccak(s.encode())


CALL_TAG = tag("everleaf/leafvault/v1/call")
EXECUTE_TAG = tag("everleaf/leafvault/v1/execute")
RECOVER_TAG = tag("everleaf/leafvault/v1/recover")


def addr_word(a) -> bytes:
    a = int(a, 16) if isinstance(a, str) else a
    assert 0 <= a < 2**160
    return u256(a)


def call_hash(target, value: int, data: bytes) -> bytes:
    return keccak(CALL_TAG + addr_word(target) + u256(value) + keccak(data))


def calls_hash(calls) -> bytes:
    return keccak(b"".join(call_hash(t, v, d) for (t, v, d) in calls))


def exec_digest(chain_id, vault, epoch, leaf_index, calls_h: bytes, max_fee, deadline) -> bytes:
    return keccak(EXECUTE_TAG + u256(chain_id) + addr_word(vault) + u256(epoch) + u256(leaf_index) + calls_h
                  + u256(max_fee) + u256(deadline))


def recover_digest(chain_id, vault, g_epoch, leaf_index, new_root: bytes, max_fee, deadline) -> bytes:
    return keccak(RECOVER_TAG + u256(chain_id) + addr_word(vault) + u256(g_epoch) + u256(leaf_index) + new_root
                  + u256(max_fee) + u256(deadline))


# ----------------------------------------------------------------------------------------------- cli

def b32(s: str) -> bytes:
    v = int(s, 16) if s.startswith("0x") else int(s)
    return u256(v)


def num(s: str) -> int:
    return int(s, 16) if s.startswith("0x") else int(s)


def hx(b: bytes) -> str:
    return "0x" + b.hex()


def out(*words: bytes):
    print("0x" + b"".join(words).hex())


def write_vectors(outdir: str):
    os.makedirs(outdir, exist_ok=True)
    seed = bytes.fromhex("0f" * 16 + "a5" * 16)
    gseed = keccak(b"everleaf test guardian seed")
    ps = pub_seed_of(seed)

    # 1. keccak + derivation + WOTS signatures.
    wots = {"params": {"n": N, "w": W, "len1": LEN1, "len2": LEN2, "len": LEN, "height": HEIGHT,
                       "reservedStart": RESERVED_START},
            "seed": hx(seed), "pubSeed": hx(ps), "cases": []}
    cases = [(KIND_MAIN, 0, 0, b"\x00" * 32), (KIND_MAIN, 0, 1, b"\xff" * 32), (KIND_MAIN, 0, 4095, keccak(b"a")),
             (KIND_MAIN, 3, 77, keccak(b"b")), (KIND_GUARDIAN, 1, 5, keccak(b"c"))]
    for kind, epoch, leaf, dg in cases:
        s = seed if kind == KIND_MAIN else gseed
        sig = sign(s, ps, kind, epoch, leaf, dg)
        lf = wots_leaf(s, ps, kind, epoch, leaf)
        assert leaf_from_sig(sig, ps, kind, epoch, leaf, dg) == lf
        wots["cases"].append({"seed": hx(s), "kind": kind, "epoch": epoch, "leaf": leaf,
                              "label": LABEL_PREFIX + tree_label(kind, epoch) + "/" + str(leaf),
                              "leafKey": hx(leaf_key(s, kind, epoch, leaf)),
                              "digest": hx(dg), "digits": digits(dg), "sig": [hx(x) for x in sig], "leafHash": hx(lf)})
    wots["keccak"] = [{"in": hx(m), "out": hx(keccak(m))} for m in
                      [b"", b"abc", bytes(range(135)), bytes(range(136)), bytes(range(137)), bytes(range(256)) * 3]]
    with open(os.path.join(outdir, "wots.json"), "w") as f:
        json.dump(wots, f, indent=1)

    # 2. Digests.
    vault = "0x1111111111111111111111111111111111111111"
    calls = [("0x2222222222222222222222222222222222222222", 10**18, b""),
             ("0x3333333333333333333333333333333333333333", 0, bytes.fromhex("a9059cbb" + "00" * 12 + "44" * 20 + "00" * 31 + "07"))]
    ch = calls_hash(calls)
    dig = {"tags": {"call": hx(CALL_TAG), "execute": hx(EXECUTE_TAG), "recover": hx(RECOVER_TAG)},
           "calls": [{"target": t, "value": str(v), "data": hx(d)} for (t, v, d) in calls],
           "callHashes": [hx(call_hash(*c)) for c in calls], "callsHash": hx(ch), "emptyCallsHash": hx(calls_hash([])),
           "exec": {"chainId": 99901, "vault": vault, "epoch": 2, "leafIndex": 9, "maxRelayFee": str(10**15),
                    "deadline": 1900000000, "digest": hx(exec_digest(99901, vault, 2, 9, ch, 10**15, 1900000000))},
           "recover": {"chainId": 56, "vault": vault, "guardianEpoch": 1, "leafIndex": 0, "newRoot": hx(keccak(b"r")),
                       "maxRelayFee": "0", "deadline": 1900000000,
                       "digest": hx(recover_digest(56, vault, 1, 0, keccak(b"r"), 0, 1900000000))}}
    with open(os.path.join(outdir, "digest.json"), "w") as f:
        json.dump(dig, f, indent=1)

    # 3. One full tree (main, epoch 0): every leaf real, as a wallet builds it.
    lvs = full_leaves(seed, ps, KIND_MAIN, 0)
    levels = build_tree(lvs, ps, KIND_MAIN, 0)
    root = levels[HEIGHT][0]
    tree = {"seed": hx(seed), "pubSeed": hx(ps), "kind": 0, "epoch": 0, "root": hx(root),
            "leaves": {str(i): hx(lvs[i]) for i in (0, 1, 2, 1000, 4079, 4080, 4095)},
            "paths": {}}
    for i in (0, 1, 1000, 4080, 4095):
        p = auth_path(levels, i)
        assert root_from_path(lvs[i], i, p, ps, KIND_MAIN, 0) == root
        tree["paths"][str(i)] = [hx(x) for x in p]
    # A signed execute against the tree, ready to submit to a vault at `vault` on chain 99901.
    dg = exec_digest(99901, vault, 0, 1, ch, 10**15, 1900000000)
    tree["signed"] = {"leafIndex": 1, "digest": hx(dg), "sig": [hx(x) for x in sign(seed, ps, 0, 0, 1, dg)]}
    with open(os.path.join(outdir, "tree.json"), "w") as f:
        json.dump(tree, f, indent=1)


def main(argv):
    cmd, a = argv[0], argv[1:]
    if cmd == "leaf":
        out(wots_leaf(b32(a[0]), b32(a[1]), num(a[2]), num(a[3]), num(a[4])))
    elif cmd == "sign":
        out(*sign(b32(a[0]), b32(a[1]), num(a[2]), num(a[3]), num(a[4]), b32(a[5])))
    elif cmd == "verify":
        sig = [b32(x) for x in a[5:5 + LEN]]
        out(leaf_from_sig(sig, b32(a[0]), num(a[1]), num(a[2]), num(a[3]), b32(a[4])))
    elif cmd == "sparse":
        seed, ps, kind, epoch, leaf = b32(a[0]), b32(a[1]), num(a[2]), num(a[3]), num(a[4])
        levels = sparse_tree(seed, ps, kind, epoch, [leaf])
        out(levels[HEIGHT][0], *auth_path(levels, leaf))
    elif cmd == "root":
        path = [b32(x) for x in a[5:5 + HEIGHT]]
        out(root_from_path(b32(a[0]), num(a[1]), path, b32(a[2]), num(a[3]), num(a[4])))
    elif cmd == "execdigest":
        out(exec_digest(num(a[0]), num(a[1]), num(a[2]), num(a[3]), b32(a[4]), num(a[5]), num(a[6])))
    elif cmd == "recoverdigest":
        out(recover_digest(num(a[0]), num(a[1]), num(a[2]), num(a[3]), b32(a[4]), num(a[5]), num(a[6])))
    elif cmd == "callshash":
        n = num(a[0])
        calls = []
        for k in range(n):
            t, v, d = a[1 + 3 * k], a[2 + 3 * k], a[3 + 3 * k]
            calls.append((num(t), num(v), bytes.fromhex(d[2:] if d.startswith("0x") else d)))
        out(calls_hash(calls))
    elif cmd == "pubseed":
        out(pub_seed_of(b32(a[0])))
    elif cmd == "vectors":
        write_vectors(a[0])
    else:
        raise SystemExit("unknown command " + cmd)


if __name__ == "__main__":
    main(sys.argv[1:])
