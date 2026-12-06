// Leaf Vault reference signer (ESM, no dependencies). Matches model/leaf.py and test/vectors/*.json.
//
// Byte strings are Uint8Array; 32-byte values may also be given as 0x-hex strings. Amounts and indices are BigInt or
// number. Nothing here stores state: the caller must keep the write-ahead ledger (mark a leaf used BEFORE releasing a
// signature made with it, and never sign twice with one leaf).

import { keccak256 } from "./keccak.mjs";

export { keccak256 };

export const N = 32;
export const W = 16;
export const LEN1 = 64;
export const LEN2 = 3;
export const LEN = 67;
export const HEIGHT = 12;
export const LEAVES = 4096;
export const RESERVED_START = 4080;
export const KIND_MAIN = 0;
export const KIND_GUARDIAN = 1;
export const LABEL_PREFIX = "everleaf/leafvault/v1/";

const enc = new TextEncoder();

// ------------------------------------------------------------------------------------------------ bytes

export function hexToBytes(h) {
  if (h instanceof Uint8Array) return h;
  const s = h.startsWith("0x") ? h.slice(2) : h;
  if (s.length % 2) throw new Error("odd hex length");
  const out = new Uint8Array(s.length / 2);
  for (let i = 0; i < out.length; i++) {
    const b = parseInt(s.slice(2 * i, 2 * i + 2), 16);
    if (Number.isNaN(b)) throw new Error("bad hex");
    out[i] = b;
  }
  return out;
}

export function bytesToHex(b) {
  let s = "0x";
  for (const x of b) s += x.toString(16).padStart(2, "0");
  return s;
}

export function concat(...parts) {
  let len = 0;
  for (const p of parts) len += p.length;
  const out = new Uint8Array(len);
  let o = 0;
  for (const p of parts) {
    out.set(p, o);
    o += p.length;
  }
  return out;
}

/** 32-byte big-endian word of a non-negative integer. */
export function u256(x) {
  let v = BigInt(x);
  if (v < 0n || v >= 1n << 256n) throw new Error("u256 out of range");
  const out = new Uint8Array(32);
  for (let i = 31; i >= 0; i--) {
    out[i] = Number(v & 0xffn);
    v >>= 8n;
  }
  return out;
}

function b32(x) {
  const b = typeof x === "string" ? hexToBytes(x) : x;
  if (b.length !== 32) throw new Error("expected 32 bytes");
  return b;
}

function addrWord(a) {
  const b = hexToBytes(a);
  if (b.length !== 20) throw new Error("expected a 20-byte address");
  return concat(new Uint8Array(12), b);
}

// ------------------------------------------------------------------------------------------------ hashing

/** adrs = type << 248 | kind << 240 | epoch << 208 | a << 176 | b << 160 | c << 144, as 32 bytes. */
export function adrs(type, kind, epoch, a = 0, b = 0, c = 0) {
  const o = new Uint8Array(32);
  o[0] = type;
  o[1] = kind;
  o[2] = (epoch >>> 24) & 0xff;
  o[3] = (epoch >>> 16) & 0xff;
  o[4] = (epoch >>> 8) & 0xff;
  o[5] = epoch & 0xff;
  o[6] = (a >>> 24) & 0xff;
  o[7] = (a >>> 16) & 0xff;
  o[8] = (a >>> 8) & 0xff;
  o[9] = a & 0xff;
  o[10] = (b >>> 8) & 0xff;
  o[11] = b & 0xff;
  o[12] = (c >>> 8) & 0xff;
  o[13] = c & 0xff;
  return o;
}

// One reusable 96-byte buffer for chain steps: pubSeed | adrs | x.
const stepBuf = new Uint8Array(96);

function chain(x, start, steps, pubSeed, kind, epoch, leaf, i) {
  if (steps === 0) return x;
  stepBuf.set(pubSeed, 0);
  stepBuf.set(adrs(0, kind, epoch, leaf, i, 0), 32);
  let v = x;
  for (let s = start; s < start + steps; s++) {
    stepBuf[44] = (s >>> 8) & 0xff;
    stepBuf[45] = s & 0xff;
    stepBuf.set(v, 64);
    v = keccak256(stepBuf);
  }
  return v;
}

function treeLabel(kind, epoch) {
  return kind === KIND_MAIN ? String(epoch) : "g" + String(epoch);
}

/** The vault's public seed for a 32-byte seed (also the factory salt). */
export function pubSeedOf(seed) {
  return keccak256(concat(b32(seed), enc.encode(LABEL_PREFIX + "pubseed")));
}

export function leafLabel(kind, epoch, leaf) {
  return LABEL_PREFIX + treeLabel(kind, epoch) + "/" + String(leaf);
}

export function leafKey(seed, kind, epoch, leaf) {
  if (!(leaf >= 0 && leaf < LEAVES)) throw new Error("leaf out of range");
  return keccak256(concat(b32(seed), enc.encode(leafLabel(kind, epoch, leaf))));
}

function chainSecrets(seed, kind, epoch, leaf) {
  const lk = leafKey(seed, kind, epoch, leaf);
  const out = [];
  for (let i = 0; i < LEN; i++) out.push(keccak256(concat(lk, u256(i))));
  return out;
}

export function digits(digest) {
  const d = b32(digest);
  const out = [];
  for (const byte of d) {
    out.push(byte >> 4, byte & 15);
  }
  let csum = 0;
  for (const x of out) csum += 15 - x;
  out.push((csum >> 8) & 15, (csum >> 4) & 15, csum & 15);
  return out;
}

function compress(pks, pubSeed, kind, epoch, leaf) {
  return keccak256(concat(pubSeed, adrs(1, kind, epoch, leaf), ...pks));
}

/** The Merkle leaf (compressed WOTS+ public key) for one leaf of a tree. */
export function wotsLeaf(seed, pubSeed, kind, epoch, leaf) {
  const ps = b32(pubSeed);
  const sks = chainSecrets(seed, kind, epoch, leaf);
  const pks = sks.map((sk, i) => chain(sk, 0, W - 1, ps, kind, epoch, leaf, i));
  return compress(pks, ps, kind, epoch, leaf);
}

/** WOTS+ signature of a 32-byte digest: 67 values of 32 bytes. ONE USE PER LEAF. */
export function sign(seed, pubSeed, kind, epoch, leaf, digest) {
  const ps = b32(pubSeed);
  const sks = chainSecrets(seed, kind, epoch, leaf);
  return digits(digest).map((d, i) => chain(sks[i], 0, d, ps, kind, epoch, leaf, i));
}

/** The leaf a signature recovers (equals wotsLeaf only for a valid signature). */
export function leafFromSig(sig, pubSeed, kind, epoch, leaf, digest) {
  const ps = b32(pubSeed);
  const pks = digits(digest).map((d, i) => chain(b32(sig[i]), d, W - 1 - d, ps, kind, epoch, leaf, i));
  return compress(pks, ps, kind, epoch, leaf);
}

// ------------------------------------------------------------------------------------------------ tree

export function node(left, right, pubSeed, kind, epoch, height, index) {
  return keccak256(concat(pubSeed, adrs(2, kind, epoch, index, height), left, right));
}

/**
 * Build a full tree. Returns levels: levels[0] = 4,096 leaves ... levels[12] = [root]. About 4.4 million keccak calls:
 * run it off the UI thread. onProgress(i) is called every 256 leaves.
 */
export function buildTree(seed, pubSeed, kind, epoch, onProgress) {
  const ps = b32(pubSeed);
  const leaves = [];
  for (let i = 0; i < LEAVES; i++) {
    leaves.push(wotsLeaf(seed, ps, kind, epoch, i));
    if (onProgress && (i & 255) === 255) onProgress(i + 1);
  }
  return levelsFromLeaves(leaves, ps, kind, epoch);
}

export function levelsFromLeaves(leaves, pubSeed, kind, epoch) {
  if (leaves.length !== LEAVES) throw new Error("need 4096 leaves");
  const ps = b32(pubSeed);
  const levels = [leaves];
  for (let h = 1; h <= HEIGHT; h++) {
    const prev = levels[h - 1];
    const cur = [];
    for (let j = 0; j < prev.length / 2; j++) cur.push(node(prev[2 * j], prev[2 * j + 1], ps, kind, epoch, h, j));
    levels.push(cur);
  }
  return levels;
}

export function rootOf(levels) {
  return levels[HEIGHT][0];
}

export function authPath(levels, leaf) {
  const p = [];
  for (let h = 0; h < HEIGHT; h++) p.push(levels[h][(leaf >> h) ^ 1]);
  return p;
}

export function rootFromPath(leafHash, leaf, path, pubSeed, kind, epoch) {
  const ps = b32(pubSeed);
  let x = b32(leafHash);
  for (let h = 0; h < HEIGHT; h++) {
    const sib = b32(path[h]);
    x = (leaf >> h) & 1 ? node(sib, x, ps, kind, epoch, h + 1, leaf >> (h + 1)) : node(x, sib, ps, kind, epoch, h + 1, leaf >> (h + 1));
  }
  return x;
}

// ------------------------------------------------------------------------------------------------ digests

const tag = (s) => keccak256(enc.encode(s));
export const CALL_TAG = tag("everleaf/leafvault/v1/call");
export const EXECUTE_TAG = tag("everleaf/leafvault/v1/execute");
export const RECOVER_TAG = tag("everleaf/leafvault/v1/recover");

/** calls: [{ target: "0x..", value: bigint|number|string, data: "0x.." | Uint8Array }] */
export function callHash(c) {
  return keccak256(concat(CALL_TAG, addrWord(c.target), u256(c.value ?? 0), keccak256(hexToBytes(c.data ?? "0x"))));
}

export function callsHash(calls) {
  return keccak256(concat(...calls.map(callHash)));
}

export function executeDigest({ chainId, vault, epoch, leafIndex, calls, maxRelayFee, deadline }) {
  return keccak256(
    concat(EXECUTE_TAG, u256(chainId), addrWord(vault), u256(epoch), u256(leafIndex), callsHash(calls), u256(maxRelayFee), u256(deadline)),
  );
}

export function recoverDigest({ chainId, vault, guardianEpoch, leafIndex, newRoot, maxRelayFee, deadline }) {
  return keccak256(
    concat(RECOVER_TAG, u256(chainId), addrWord(vault), u256(guardianEpoch), u256(leafIndex), b32(newRoot), u256(maxRelayFee), u256(deadline)),
  );
}

// ------------------------------------------------------------------------------------------------ addresses

/** The ERC-1167 clone address the factory deploys for (firstRoot, salt). */
export function predictVault(factory, implementation, firstRoot, salt) {
  const initCode = concat(
    hexToBytes("0x3d602d80600a3d3981f3363d3d373d3d3d363d73"),
    hexToBytes(implementation),
    hexToBytes("0x5af43d82803e903d91602b57fd5bf3"),
  );
  const s = keccak256(concat(b32(firstRoot), b32(salt)));
  const h = keccak256(concat(new Uint8Array([0xff]), hexToBytes(factory), s, keccak256(initCode)));
  return bytesToHex(h.subarray(12));
}

// ------------------------------------------------------------------------------------------------ calldata

export function selector(signature) {
  return keccak256(enc.encode(signature)).subarray(0, 4);
}

const CALL_TUPLE = "(address,uint256,bytes)[]";
export const SIG = {
  execute: `execute(bytes32[67],uint256,bytes32[12],${CALL_TUPLE},uint256,uint256)`,
  deployAndExecute: `deployAndExecute(bytes32,bytes32,bytes32[67],uint256,bytes32[12],${CALL_TUPLE},uint256,uint256)`,
  proposeRecovery: "proposeRecovery(bytes32[67],uint256,bytes32[12],bytes32,uint256,uint256)",
  executeRecovery: "executeRecovery()",
  setRoot: "setRoot(bytes32)",
  setGuardian: "setGuardian(bytes32)",
  cancelRecovery: "cancelRecovery()",
  deploy: "deploy(bytes32,bytes32)",
};

function pad32(b) {
  const r = b.length % 32;
  return r === 0 ? b : concat(b, new Uint8Array(32 - r));
}

/** ABI encoding of a (address,uint256,bytes)[] value (the tail; the caller writes its offset). */
function encodeCalls(calls) {
  const heads = [];
  const tails = [];
  let off = 32 * calls.length;
  for (const c of calls) {
    heads.push(u256(off));
    const data = hexToBytes(c.data ?? "0x");
    const t = concat(addrWord(c.target), u256(c.value ?? 0), u256(96), u256(data.length), pad32(data));
    tails.push(t);
    off += t.length;
  }
  return concat(u256(calls.length), ...heads, ...tails);
}

function words(arr, n) {
  if (arr.length !== n) throw new Error(`expected ${n} words`);
  return concat(...arr.map(b32));
}

/** Calldata for LeafVault.execute. */
export function encodeExecute({ sig, leafIndex, authPath: path, calls, maxRelayFee, deadline }) {
  // static head: 67 + 1 + 12 words, then the calls offset, fee, deadline
  const headLen = 32 * (67 + 1 + 12 + 3);
  return concat(selector(SIG.execute), words(sig, 67), u256(leafIndex), words(path, 12), u256(headLen), u256(maxRelayFee), u256(deadline), encodeCalls(calls));
}

/** Calldata for LeafVaultFactory.deployAndExecute (the first spend of a counterfactual vault). */
export function encodeDeployAndExecute({ firstRoot, salt, sig, leafIndex, authPath: path, calls, maxRelayFee, deadline }) {
  const headLen = 32 * (2 + 67 + 1 + 12 + 3);
  return concat(
    selector(SIG.deployAndExecute),
    b32(firstRoot),
    b32(salt),
    words(sig, 67),
    u256(leafIndex),
    words(path, 12),
    u256(headLen),
    u256(maxRelayFee),
    u256(deadline),
    encodeCalls(calls),
  );
}

export function encodeProposeRecovery({ sig, leafIndex, authPath: path, newRoot, maxRelayFee, deadline }) {
  return concat(selector(SIG.proposeRecovery), words(sig, 67), u256(leafIndex), words(path, 12), b32(newRoot), u256(maxRelayFee), u256(deadline));
}

/** Self-calls a batch may contain (as { target: vault, value: 0, data }). */
export const encodeSetRoot = (newRoot) => bytesToHex(concat(selector(SIG.setRoot), b32(newRoot)));
export const encodeSetGuardian = (root) => bytesToHex(concat(selector(SIG.setGuardian), b32(root)));
export const encodeCancelRecovery = () => bytesToHex(selector(SIG.cancelRecovery));
export const encodeExecuteRecovery = () => bytesToHex(selector(SIG.executeRecovery));
export const encodeErc20Transfer = (to, amount) =>
  bytesToHex(concat(selector("transfer(address,uint256)"), addrWord(to), u256(amount)));
