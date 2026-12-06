#!/usr/bin/env bash
# Exports the ABIs the server needs to abi/, plus abi/events.json (every event signature with its topic0).
set -euo pipefail
cd "$(dirname "$0")/.."
forge build >/dev/null
test -f out-ntt/NttManager.sol/NttManager.json || script/build-ntt.sh
python3 - <<'PY'
import json, os, subprocess
ours = ["LeafMirror", "LeafStakePool", "LeafChallengeRegistry", "LeafFundedAccount", "LeafFundedAccountFactory", "LeafPoolTwapOracle",
        "LeafFixedPriceOracle", "LeafV4SwapAdapter", "LeafInfinitySwapAdapter", "LeafLpLocker", "LeafV4SpotReader", "LeafInfinitySpotReader"]
ntt = ["NttManager", "WormholeTransceiver"]
def find(out, name):
    for root, _, files in os.walk(out):
        if f"{name}.json" in files and root.endswith(".sol"):
            p = os.path.join(root, f"{name}.json")
            j = json.load(open(p))
            if j.get("abi"):
                return j["abi"]
    raise SystemExit(f"no artifact for {name}")
os.makedirs("abi", exist_ok=True)
events = {}
for name, out in [(n, "out") for n in ours] + [(n, "out-ntt") for n in ntt]:
    abi = find(out, name)
    json.dump(abi, open(f"abi/{name}.json", "w"), indent=2)
    for e in abi:
        if e["type"] != "event":
            continue
        def t(i):
            if i["type"].startswith("tuple"):
                return "(" + ",".join(t(c) for c in i["components"]) + ")" + i["type"][5:]
            return i["type"]
        sig = f'{e["name"]}({",".join(t(i) for i in e["inputs"])})'
        topic = subprocess.check_output(["cast", "keccak", sig], text=True).strip()
        events.setdefault(name, []).append({"signature": sig, "topic0": topic})
json.dump(events, open("abi/events.json", "w"), indent=2)
print("exported", len(ours) + len(ntt), "ABIs")
PY
