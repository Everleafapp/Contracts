#!/usr/bin/env python3
"""Builds deployments/<chainId>.json and the Deployments table in README.md from each project's own records.

Sources of truth: launch/deployments/<id>.json, vault/deployments/<id>.json, funded/deployments/<id>.json (written by
each project's deploy script). This script only reads those and rewrites:
  deployments/<chainId>.json   every Leaf contract on that chain, by project
  README.md                    the part between <!-- deployments:start --> and <!-- deployments:end -->

  python3 deployments/build.py            (from the repository root; no network)
  python3 deployments/build.py --check    exits 1 if anything it would write differs from what is committed
"""
import glob, json, os, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHAINS = json.load(open(os.path.join(ROOT, "deployments", "chains.json")))
SOURCIFY = "https://repo.sourcify.dev/{chain}/{address}"

# key in the project's record -> (contract name, source path inside the project). Spot readers and swap adapters
# depend on the chain's DEX.
LAUNCH = {
    "factory": ("LeafFactory", "src/LeafFactory.sol"),
    "router": ("LeafRouter", "src/LeafRouter.sol"),
    "feeVault": ("LeafFeeVault", "src/LeafFeeVault.sol"),
    "escrow": ("LeafEscrow", "src/LeafEscrow.sol"),
    "locker": ("LeafLocker", "src/LeafLocker.sol"),
    "hook": ("LeafHook", "src/LeafHook.sol"),
    "tokenDeployer": ("LeafTokenDeployer", "src/LeafTokenDeployer.sol"),
    "tokenImplementation": ("LeafToken", "src/LeafToken.sol"),
}
VAULT = {
    "factory": ("LeafVaultFactory", "src/LeafVaultFactory.sol"),
    "implementation": ("LeafVault", "src/LeafVault.sol"),
}
FUNDED = {
    "fundedAccountFactory": ("LeafFundedAccountFactory", "src/funded/LeafFundedAccountFactory.sol"),
    "fundedAccountImplementation": ("LeafFundedAccount", "src/funded/LeafFundedAccount.sol"),
    "stakePool": ("LeafStakePool", "src/funded/LeafStakePool.sol"),
    "challengeRegistry": ("LeafChallengeRegistry", "src/funded/LeafChallengeRegistry.sol"),
    "stakeOracle": ("LeafPoolTwapOracle", "src/oracle/LeafPoolTwapOracle.sol"),
    "tradeOracle": ("LeafPoolTwapOracle", "src/oracle/LeafPoolTwapOracle.sol"),
    "spotReader": ({"uniswap-v4": "LeafV4SpotReader", "pancakeswap-infinity": "LeafInfinitySpotReader"},
                   "src/oracle/LeafSpotReaders.sol"),
    "swapAdapter": ({"uniswap-v4": "LeafV4SwapAdapter", "pancakeswap-infinity": "LeafInfinitySwapAdapter"},
                    {"uniswap-v4": "src/adapters/LeafV4SwapAdapter.sol",
                     "pancakeswap-infinity": "src/adapters/LeafInfinitySwapAdapter.sol"}),
    "lpLocker": ("LeafLpLocker", "src/pools/LeafLpLocker.sol"),
}
PROJECTS = [("launch", LAUNCH), ("vault", VAULT), ("funded", FUNDED)]
TITLES = {"launch": "Launch (16 launch types)", "vault": "Leaf Vault", "funded": "Funded (stack deployed off)"}


def pick(v, dex):
    return v[dex] if isinstance(v, dict) else v


def load():
    """{chainId: {project: {key: {"contract", "source", "address"}}, ...}}"""
    out = {}
    for proj, keys in PROJECTS:
        for f in sorted(glob.glob(os.path.join(ROOT, proj, "deployments", "*.json"))):
            rec = json.load(open(f))
            cid = str(rec["chainId"])
            flat = rec.get("contracts", rec)
            dex = rec.get("dex", "")
            entry = {}
            for k, (name, src) in keys.items():
                if k in flat:
                    entry[k] = {"contract": pick(name, dex), "source": f"{proj}/{pick(src, dex)}", "address": flat[k]}
            out.setdefault(cid, {})[proj] = entry
    return dict(sorted(out.items(), key=lambda kv: int(kv[0])))


def per_chain_files(data):
    files = {}
    for cid, projs in data.items():
        doc = {"chainId": int(cid), "chain": CHAINS[cid]["name"]}
        for proj, _ in PROJECTS:
            if proj in projs:
                doc[proj] = {k: {"contract": v["contract"], "address": v["address"], "source": v["source"],
                                 "sourcify": SOURCIFY.format(chain=cid, address=v["address"])}
                             for k, v in projs[proj].items()}
        files[os.path.join(ROOT, "deployments", f"{cid}.json")] = json.dumps(doc, indent=2) + "\n"
    return files


def table(data):
    lines = ["Every address below is verified on Sourcify with an exact match: the runtime bytecode, metadata hash included,",
             "and the creation bytecode wherever Sourcify could read the creation transaction. Links open the verified",
             "sources per chain. Per-chain JSON: `deployments/<chainId>.json`. Check them yourself:",
             "`python3 deployments/check-sourcify.py` (see [Verify it yourself](#verify-it-yourself)).", ""]
    for proj, keys in PROJECTS:
        chains = [cid for cid in data if proj in data[cid]]
        lines += [f"### {TITLES[proj]}", "",
                  f"On {len(chains)} chains: " + ", ".join(f"{CHAINS[c]['name']} ({c})" for c in chains) + ".", "",
                  "| Contract | Address | Sourcify |", "| --- | --- | --- |"]
        for k in keys:
            rows = {}  # (contract, address) -> [chain ids]
            for cid in chains:
                v = data[cid][proj].get(k)
                if v:
                    rows.setdefault((v["contract"], v["address"].lower(), v["address"]), []).append(cid)
            for (name, _, addr), cids in rows.items():
                label = name if k not in ("stakeOracle", "tradeOracle") else f"{name} ({k[:-6]})"
                if k in ("tokenImplementation", "implementation", "fundedAccountImplementation"):
                    label += " (implementation)"
                links = " · ".join(f"[{CHAINS[c]['short']}]({SOURCIFY.format(chain=c, address=addr)})" for c in cids)
                lines.append(f"| `{label}` | `{addr}` | {links} |")
        lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def main():
    check = "--check" in sys.argv
    data = load()
    files = per_chain_files(data)
    readme_path = os.path.join(ROOT, "README.md")
    readme = open(readme_path).read()
    a, b = "<!-- deployments:start -->\n", "<!-- deployments:end -->"
    i, j = readme.index(a) + len(a), readme.index(b)
    files[readme_path] = readme[:i] + "\n" + table(data) + "\n" + readme[j:]
    stale = [p for p, text in files.items() if not os.path.exists(p) or open(p).read() != text]
    if check:
        for p in stale:
            print("out of date:", os.path.relpath(p, ROOT))
        sys.exit(1 if stale else 0)
    for p in stale:
        open(p, "w").write(files[p])
        print("wrote", os.path.relpath(p, ROOT))


if __name__ == "__main__":
    main()
