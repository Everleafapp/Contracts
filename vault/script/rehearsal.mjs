// Fork rehearsal driver: run by script/rehearse.sh against an anvil fork that already has the factory deployed.
// Uses three fresh random addresses that rehearse.sh impersonated and funded on the fork (no private key exists for
// them): DEPLOYER, RELAYER (submits every vault transaction) and OLD_WALLET (the exposed wallet that deposits).
// Vault seeds are random per run and never written anywhere.
//
//   node script/rehearsal.mjs <rpc> <factory-json> <out-json> <upstream-rpc>

import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { randomBytes } from "node:crypto";
import * as L from "../js/leaf.mjs";

const [rpc, factoryJson, outPath, upstream] = process.argv.slice(2);
const hex = L.bytesToHex;
const log = (...a) => console.log("[rehearsal]", ...a);

let rpcId = 0;
async function call(url, method, params = []) {
  let r;
  for (let attempt = 1; ; attempt++) {
    try {
      r = await fetch(url, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }) });
      break;
    } catch (e) {
      // anvil can be slow to answer while it fetches fork state; retry network errors (not RPC errors)
      if (attempt >= 5) throw e;
      await new Promise((res) => setTimeout(res, 1000 * attempt));
    }
  }
  const j = await r.json();
  if (j.error) throw Object.assign(new Error(`${method}: ${j.error.message}`), { rpcError: j.error });
  return j.result;
}
const anvil = (m, p) => call(rpc, m, p);

const ethCall = (to, data) => anvil("eth_call", [{ to, data: typeof data === "string" ? data : hex(data) }, "latest"]);
const word = (h, i = 0) => BigInt("0x" + h.slice(2 + 64 * i, 2 + 64 * (i + 1)));
const addrOf = (h) => "0x" + h.slice(26, 66);
const sel = (s) => hex(L.selector(s));
const pad = (x) => hex(L.u256(x)).slice(2);
const padAddr = (a) => a.toLowerCase().replace("0x", "").padStart(64, "0");

const fmt = (wei, d = 18) => {
  const s = wei.toString().padStart(d + 1, "0");
  return `${s.slice(0, -d)}.${s.slice(-d).replace(/0+$/, "") || "0"}`;
};

async function main() {
  // ---------------------------------------------------------------- keys and every tree, before touching the fork
  // (a public RPC prunes old state within a minute or two on fast chains, so the on-chain part must run quickly)
  const seed = randomBytes(32);
  const guardianSeed = randomBytes(32);
  const newDeviceSeed = randomBytes(32);
  const pubSeed = L.pubSeedOf(seed);
  const t0 = Date.now();
  const main0 = L.buildTree(seed, pubSeed, 0, 0); // main tree, epoch 0
  const gEpoch = 1; // a fresh vault's first guardian is built for guardian epoch 1
  const gTree = L.buildTree(guardianSeed, pubSeed, 1, gEpoch);
  const main1 = L.buildTree(seed, pubSeed, 0, 1); // the regrown tree
  const recovered = L.buildTree(newDeviceSeed, pubSeed, 0, 2); // the guardian-installed tree (epoch 2)
  const root0 = L.rootOf(main0);
  log(`4 full trees built in ${((Date.now() - t0) / 1000).toFixed(1)} s`);
  if (process.env.READY_FILE) writeFileSync(process.env.READY_FILE, "ready\n");
  if (process.env.GO_FILE) {
    while (!existsSync(process.env.GO_FILE)) await new Promise((r) => setTimeout(r, 200));
  }

  const fac = JSON.parse(readFileSync(factoryJson));
  const factory = fac.factory;
  const chainId = Number(await anvil("eth_chainId"));
  const { DEPLOYER: deployer, RELAYER: relayer, OLD_WALLET: oldWallet } = JSON.parse(readFileSync(process.env.ACCOUNTS_FILE));
  const upstreamPrice = BigInt(await call(upstream, "eth_gasPrice"));
  const forkPrice = BigInt(await anvil("eth_gasPrice"));
  // The live chain's gas price (the fork runs with base fee 0, so this is what each transaction pays).
  const gasPrice = upstreamPrice;
  const forkBlock = Number(await anvil("eth_blockNumber"));
  const native = chainId === 56 ? "BNB" : "HYPE";
  log(`chain ${chainId}, fork block ${forkBlock}, gas price ${gasPrice} wei (upstream ${upstreamPrice})`);

  const implementation = addrOf(await ethCall(factory, sel("implementation()")));
  const txs = [];
  const checks = [];
  const check = (name, ok, detail = "") => {
    checks.push({ name, ok, detail });
    log(`${ok ? "PASS" : "FAIL"} ${name} ${detail}`);
    if (!ok && !process.env.SOFT) throw new Error("check failed: " + name);
  };

  async function send(from, to, data, value = 0n, label) {
    const before = BigInt(await anvil("eth_getBalance", [from, "latest"]));
    const hash = await anvil("eth_sendTransaction", [{ from, to, data: typeof data === "string" ? data : hex(data), value: "0x" + value.toString(16), gasPrice: "0x" + gasPrice.toString(16), gas: "0x" + (3_000_000).toString(16) }]);
    let rc = null;
    for (let i = 0; i < 50 && !rc; i++) {
      rc = await anvil("eth_getTransactionReceipt", [hash]);
      if (!rc) await new Promise((r) => setTimeout(r, 100));
    }
    const after = BigInt(await anvil("eth_getBalance", [from, "latest"]));
    if (process.env.DEBUG) log("debug", from, before, after, rc.gasUsed, rc.effectiveGasPrice, JSON.stringify(rc.logs.map((l) => l.topics)));
    const gasUsed = BigInt(rc.gasUsed);
    const eff = BigInt(rc.effectiveGasPrice);
    const cost = gasUsed * eff;
    const relayFee = after - before + cost + value; // what the sender got back from the vault
    // relayFee as the vault's own event reports it (Executed or GuardianProposed: the last data word)
    const EXECUTED = hex(L.keccak256(new TextEncoder().encode("Executed(uint32,uint256,address,bytes32,uint256,uint256)")));
    const PROPOSED = hex(L.keccak256(new TextEncoder().encode("GuardianProposed(bytes32,uint64,uint256,address,uint256)")));
    const ev = rc.logs.find((l) => l.topics[0] === EXECUTED || l.topics[0] === PROPOSED);
    const eventFee = ev ? BigInt("0x" + ev.data.slice(-64)) : 0n;
    const entry = { label, hash, eventRelayFeeWei: eventFee.toString(), status: Number(rc.status), gasUsed: Number(gasUsed), effectiveGasPrice: eff.toString(), txCostWei: cost.toString(), relayFeeWei: relayFee.toString(), from, to, block: Number(rc.blockNumber), calldataBytes: ((typeof data === "string" ? data.length - 2 : data.length * 2)) / 2 };
    txs.push(entry);
    log(`${label}: status ${entry.status}, gas ${gasUsed}, cost ${fmt(cost)} ${native}, refund ${fmt(relayFee)} ${native} (event ${fmt(eventFee)}, logs ${rc.logs.length})`);
    if (entry.status !== 1) throw new Error(label + " failed");
    return entry;
  }

  const now = async () => Number((await anvil("eth_getBlockByNumber", ["latest", false])).timestamp);
  const balance = async (a) => BigInt(await anvil("eth_getBalance", [a, "latest"]));
  const vaultView = async (v, s) => word(await ethCall(v, sel(s)));

  // ---------------------------------------------------------------- 1. counterfactual address
  const predicted = addrOf(await ethCall(factory, sel("predict(bytes32,bytes32)") + hex(root0).slice(2) + hex(pubSeed).slice(2)));
  check("factory.predict == JS predictVault", predicted.toLowerCase() === L.predictVault(factory, implementation, root0, pubSeed).toLowerCase(), predicted);
  const vault = predicted;
  check("vault not deployed yet", (await anvil("eth_getCode", [vault, "latest"])) === "0x");

  // ---------------------------------------------------------------- 2. deposits before the vault exists
  const recipient = hex(randomBytes(20));
  await send(oldWallet, vault, "0x", 10n ** 18n, `deposit 1 ${native} to the counterfactual vault (old wallet)`);
  let token;
  let tokenNote;
  if (chainId === 56) {
    token = "0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c"; // WBNB
    tokenNote = "WBNB (real token on the fork)";
  } else {
    const art = JSON.parse(readFileSync(new URL("../out/Mocks.sol/MockERC20.json", import.meta.url)));
    const h = await anvil("eth_sendTransaction", [{ from: deployer, data: art.bytecode.object, gasPrice: "0x" + gasPrice.toString(16), gas: "0x" + (3_000_000).toString(16) }]);
    let rc = null;
    for (let i = 0; i < 50 && !rc; i++) {
      rc = await anvil("eth_getTransactionReceipt", [h]);
      if (!rc) await new Promise((r) => setTimeout(r, 100));
    }
    token = rc.contractAddress;
    tokenNote = "test ERC-20 deployed on the fork (no common ERC-20 picked on this chain)";
    await send(deployer, token, sel("mint(address,uint256)") + padAddr(vault) + pad(1000n * 10n ** 18n), 0n, "mint 1000 test tokens to the counterfactual vault");
  }

  // ---------------------------------------------------------------- helpers to sign and relay
  const maxFee = chainId === 56 ? 10n ** 15n : 10n ** 16n; // 0.001 BNB / 0.01 HYPE cap per transaction
  async function signedExec(tree, s, epoch, leafIndex, calls, label, viaFactory = false) {
    const deadline = (await now()) + 3600;
    const digest = L.executeDigest({ chainId, vault, epoch, leafIndex, calls, maxRelayFee: maxFee, deadline });
    const sig = L.sign(s, pubSeed, 0, epoch, leafIndex, digest);
    const args = { sig, leafIndex, authPath: L.authPath(tree, leafIndex), calls, maxRelayFee: maxFee, deadline };
    const data = viaFactory ? L.encodeDeployAndExecute({ firstRoot: root0, salt: pubSeed, ...args }) : L.encodeExecute(args);
    const e = await send(relayer, viaFactory ? factory : vault, data, 0n, label);
    e.relayFeeCapWei = maxFee.toString();
    return { e, data };
  }

  // ---------------------------------------------------------------- 3. first spend deploys the vault
  const r0 = await balance(recipient);
  const first = await signedExec(main0, seed, 0, 0, [{ target: recipient, value: 10n ** 17n, data: "0x" }], "first spend: deploy + native transfer 0.1 (leaf 0, deployAndExecute)", true);
  if (process.env.DEBUG) log("debug vault balance", await balance(vault), "relayer", await balance(relayer), "block", await anvil("eth_blockNumber"));
  check("vault deployed by its first spend", (await anvil("eth_getCode", [vault, "latest"])) !== "0x");
  check("isVault", word(await ethCall(factory, sel("isVault(address)") + padAddr(vault))) === 1n);
  check("recipient got 0.1", (await balance(recipient)) - r0 === 10n ** 17n);
  check("relay refund within cap", BigInt(first.e.relayFeeWei) <= maxFee);

  // ---------------------------------------------------------------- 4. plain native transfer and ERC-20
  const plain = await signedExec(main0, seed, 0, 1, [{ target: recipient, value: 5n * 10n ** 16n, data: "0x" }], "native transfer 0.05 (leaf 1)");
  let nextLeaf = 2;
  if (chainId === 56) {
    await signedExec(main0, seed, 0, 2, [{ target: token, value: 2n * 10n ** 17n, data: sel("deposit()") }], "wrap 0.2 BNB into WBNB (leaf 2)");
    nextLeaf = 3;
  }
  const amount = chainId === 56 ? 5n * 10n ** 16n : 100n * 10n ** 18n;
  await signedExec(main0, seed, 0, nextLeaf, [{ target: token, value: 0n, data: L.encodeErc20Transfer(recipient, amount) }], `ERC-20 transfer (leaf ${nextLeaf})`);
  const tb = word(await ethCall(token, sel("balanceOf(address)") + padAddr(recipient)));
  check("recipient got the ERC-20", tb === amount, tb.toString());

  // skip-forward: jump from nextLeaf to 10
  await signedExec(main0, seed, 0, 10, [{ target: recipient, value: 1n, data: "0x" }], "skip-forward to leaf 10");
  check("nextLeaf == 11", (await vaultView(vault, "nextLeaf()")) === 11n);

  // ---------------------------------------------------------------- 5. attacks refused
  let replayRefused = false;
  try {
    await anvil("eth_call", [{ from: relayer, to: vault, data: hex(plain.data) }, "latest"]);
  } catch (e) {
    replayRefused = true;
  }
  check("replaying a spent leaf's transaction is refused", replayRefused);

  // ---------------------------------------------------------------- 6. guardian set with a reserved leaf
  check("guardian epoch will be 1", Number(await vaultView(vault, "guardianEpoch()")) + 1 === gEpoch);
  await signedExec(main0, seed, 0, 4080, [{ target: vault, value: 0n, data: L.encodeSetGuardian(L.rootOf(gTree)) }], "set guardian (reserved leaf 4080)");

  // ---------------------------------------------------------------- 7. regrow with a reserved leaf
  await signedExec(main0, seed, 0, 4081, [{ target: vault, value: 0n, data: L.encodeSetRoot(L.rootOf(main1)) }], "regrow: setRoot to tree 1 (reserved leaf 4081)");
  check("epoch 1, counters reset", (await vaultView(vault, "epoch()")) === 1n && (await vaultView(vault, "nextLeaf()")) === 0n);
  await signedExec(main1, seed, 1, 0, [{ target: recipient, value: 5n * 10n ** 16n, data: "0x" }], "native transfer from the regrown tree (epoch 1, leaf 0)");

  // ---------------------------------------------------------------- 8. guardian recovery (lost seed)
  const newRoot = L.rootOf(recovered);
  {
    const deadline = (await now()) + 3600;
    const digest = L.recoverDigest({ chainId, vault, guardianEpoch: gEpoch, leafIndex: 0, newRoot, maxRelayFee: maxFee, deadline });
    const sig = L.sign(guardianSeed, pubSeed, 1, gEpoch, 0, digest);
    const e = await send(relayer, vault, L.encodeProposeRecovery({ sig, leafIndex: 0, authPath: L.authPath(gTree, 0), newRoot, maxRelayFee: maxFee, deadline }), 0n, "guardian proposes a new root (guardian leaf 0)");
    e.relayFeeCapWei = maxFee.toString();
  }
  let early = false;
  try {
    await anvil("eth_call", [{ from: relayer, to: vault, data: L.encodeExecuteRecovery() }, "latest"]);
  } catch {
    early = true;
  }
  check("recovery cannot run before 7 days", early);
  await anvil("evm_increaseTime", [7 * 24 * 3600 + 1]);
  await anvil("evm_mine", []);
  await send(relayer, vault, L.encodeExecuteRecovery(), 0n, "executeRecovery after 7 days (anyone)");
  check("root replaced by guardian, epoch 2", (await vaultView(vault, "epoch()")) === 2n && hex(L.u256(await vaultView(vault, "root()"))) === hex(newRoot));
  await signedExec(recovered, newDeviceSeed, 2, 0, [{ target: recipient, value: 5n * 10n ** 16n, data: "0x" }], "native transfer from the recovered tree (epoch 2, leaf 0)");

  // ---------------------------------------------------------------- refunds: every signed transaction
  for (const t of txs.filter((t) => t.relayFeeCapWei)) {
    const fee = BigInt(t.relayFeeWei);
    const cost = BigInt(t.txCostWei);
    t.refundOverCostPct = Number(((fee - cost) * 100000n) / cost) / 1000;
    check(`refund == event fee, <= cap, within 5% of real cost: ${t.label}`, fee === BigInt(t.eventRelayFeeWei) && fee <= BigInt(t.relayFeeCapWei) && t.refundOverCostPct > -5 && t.refundOverCostPct < 5, `${t.refundOverCostPct}%`);
  }

  // ---------------------------------------------------------------- record
  const out = {
    chainId,
    forkedFrom: upstream,
    forkBlock,
    gasPriceWei: gasPrice.toString(),
    nativeSymbol: native,
    factory,
    implementation,
    vault,
    token,
    tokenNote,
    relayFeeCapWei: maxFee.toString(),
    accounts: { deployer, relayer, oldWallet, note: "fresh random addresses impersonated on the fork; no private key exists" },
    seeds: "random per run, in memory only, never written",
    txs,
    checks,
    allStatus1: txs.every((t) => t.status === 1),
  };
  writeFileSync(outPath, JSON.stringify(out, null, 1) + "\n");
  log(`wrote ${outPath}`);
}

main().catch((e) => {
  console.error("[rehearsal] FAILED:", e.message);
  process.exit(1);
});
