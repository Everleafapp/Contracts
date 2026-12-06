// node --test js/   (FULL=1 also rebuilds the whole 4,096-leaf vector tree: about half a minute)
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as L from "./leaf.mjs";

const vec = (f) => JSON.parse(readFileSync(new URL(`../test/vectors/${f}`, import.meta.url)));
const wots = vec("wots.json");
const dig = vec("digest.json");
const tree = vec("tree.json");
const hex = L.bytesToHex;

test("keccak256 matches the vectors", () => {
  for (const c of wots.keccak) assert.equal(hex(L.keccak256(L.hexToBytes(c.in))), c.out);
});

test("pubSeed, labels, leaf keys, digits, signatures, leaves", () => {
  assert.equal(hex(L.pubSeedOf(wots.seed)), wots.pubSeed);
  for (const c of wots.cases) {
    assert.equal(L.leafLabel(c.kind, c.epoch, c.leaf), c.label);
    assert.equal(hex(L.leafKey(c.seed, c.kind, c.epoch, c.leaf)), c.leafKey);
    assert.deepEqual(L.digits(c.digest), c.digits);
    const sig = L.sign(c.seed, wots.pubSeed, c.kind, c.epoch, c.leaf, c.digest);
    assert.deepEqual(sig.map(hex), c.sig);
    assert.equal(hex(L.wotsLeaf(c.seed, wots.pubSeed, c.kind, c.epoch, c.leaf)), c.leafHash);
    assert.equal(hex(L.leafFromSig(c.sig, wots.pubSeed, c.kind, c.epoch, c.leaf, c.digest)), c.leafHash);
  }
});

test("a tampered signature or digest recovers another leaf", () => {
  const c = wots.cases[3];
  const sig = c.sig.map(L.hexToBytes);
  sig[5] = L.keccak256(sig[5]);
  assert.notEqual(hex(L.leafFromSig(sig, wots.pubSeed, c.kind, c.epoch, c.leaf, c.digest)), c.leafHash);
  assert.notEqual(hex(L.leafFromSig(c.sig, wots.pubSeed, c.kind, c.epoch, c.leaf, wots.cases[2].digest)), c.leafHash);
});

test("auth paths hash to the vector root", () => {
  for (const [i, p] of Object.entries(tree.paths)) {
    const r = L.rootFromPath(tree.leaves[i], Number(i), p, tree.pubSeed, 0, 0);
    assert.equal(hex(r), tree.root);
  }
  assert.equal(hex(L.wotsLeaf(tree.seed, tree.pubSeed, 0, 0, 1000)), tree.leaves["1000"]);
});

test("digests and call hashes", () => {
  assert.equal(hex(L.CALL_TAG), dig.tags.call);
  assert.equal(hex(L.EXECUTE_TAG), dig.tags.execute);
  assert.equal(hex(L.RECOVER_TAG), dig.tags.recover);
  const calls = dig.calls.map((c) => ({ target: c.target, value: BigInt(c.value), data: c.data }));
  assert.deepEqual(calls.map(L.callHash).map(hex), dig.callHashes);
  assert.equal(hex(L.callsHash(calls)), dig.callsHash);
  assert.equal(hex(L.callsHash([])), dig.emptyCallsHash);
  const e = dig.exec;
  assert.equal(
    hex(L.executeDigest({ chainId: e.chainId, vault: e.vault, epoch: e.epoch, leafIndex: e.leafIndex, calls, maxRelayFee: BigInt(e.maxRelayFee), deadline: e.deadline })),
    e.digest,
  );
  const r = dig.recover;
  assert.equal(
    hex(L.recoverDigest({ chainId: r.chainId, vault: r.vault, guardianEpoch: r.guardianEpoch, leafIndex: r.leafIndex, newRoot: r.newRoot, maxRelayFee: BigInt(r.maxRelayFee), deadline: r.deadline })),
    r.digest,
  );
  // The signed vector: JS signs the same digest to the same signature.
  const s = tree.signed;
  const d = L.executeDigest({ chainId: 99901, vault: e.vault, epoch: 0, leafIndex: 1, calls, maxRelayFee: 10n ** 15n, deadline: 1900000000 });
  assert.equal(hex(d), s.digest);
  assert.deepEqual(L.sign(tree.seed, tree.pubSeed, 0, 0, 1, d).map(hex), s.sig);
});

test("selectors", () => {
  assert.equal(hex(L.selector("transfer(address,uint256)")), "0xa9059cbb");
});

test("full 4,096-leaf tree root", { skip: !process.env.FULL }, () => {
  const levels = L.buildTree(tree.seed, tree.pubSeed, 0, 0);
  assert.equal(hex(L.rootOf(levels)), tree.root);
  assert.deepEqual(L.authPath(levels, 4095).map(hex), tree.paths["4095"]);
});
