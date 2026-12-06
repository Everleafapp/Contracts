#!/usr/bin/env python3
"""Summarises a fork rehearsal: every broadcast transaction, its receipt status and gas, plus post-checks."""
import json, subprocess, sys

chain, block, spoke, funded, seed, rpc, leaf, manager, locker, nft, nft_owner = sys.argv[1:12]

def cast(*a):
    return subprocess.check_output(["cast", *a, "--rpc-url", rpc], text=True).strip()

def summarise(path):
    j = json.load(open(path))
    rec = {r["transactionHash"]: r for r in j.get("receipts", [])}
    out = []
    for t in j["transactions"]:
        r = rec.get(t["hash"], {})
        out.append({
            "contract": t.get("contractName"),
            "type": t["transactionType"],
            "function": t.get("function"),
            "address": t.get("contractAddress") or t["transaction"].get("to"),
            "hash": t["hash"],
            "status": int(r.get("status", "0x0"), 16),
            "gasUsed": int(r.get("gasUsed", "0x0"), 16),
        })
    return out

steps = {"spoke": summarise(spoke), "funded": summarise(funded), "seed": summarise(seed)}
all_ok = all(s["status"] == 1 for v in steps.values() for s in v)
gas = sum(s["gasUsed"] for v in steps.values() for s in v)
checks = {
    "leaf_minter_is_manager": cast("call", leaf, "minter()(address)").lower() == manager.lower(),
    "leaf_total_supply": cast("call", leaf, "totalSupply()(uint256)").split()[0],
    "manager_owner": cast("call", manager, "owner()(address)"),
    "lp_nft_id": int(nft),
    "lp_nft_owner_is_locker": nft_owner.lower() == locker.lower(),
}
doc = {
    "chain": chain,
    "fork_block": int(block),
    "note": "anvil fork rehearsal, senders impersonated, nothing sent to the live network; LEAF minted by impersonating the NTT manager (stands in for a bridge transfer)",
    "all_status_1": all_ok,
    "total_gas": gas,
    "checks": checks,
    "steps": steps,
}
json.dump(doc, open(f"deployments/rehearsal/{chain}.json", "w"), indent=2)
print(json.dumps({"all_status_1": all_ok, "total_gas": gas, "checks": checks}, indent=2))
