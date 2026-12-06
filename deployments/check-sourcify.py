#!/usr/bin/env python3
"""Checks every deployed address against Sourcify and against the sources in this repository.

For each contract in deployments/<chainId>.json it asks Sourcify's public API for the verified contract and checks:
  1. the runtime bytecode is an exact match (metadata hash included), and so is the creation bytecode wherever
     Sourcify could read the creation transaction;
  2. the verified contract is the one named here (fully qualified name);
  3. every source file Sourcify holds for it is byte-identical to the file at the same path in this repository
     (launch/, vault/ or funded/, libraries included: run `git submodule update --init` first).

Since the metadata hash in the bytecode commits to every source file and the compiler settings, (1) + (3) mean the
code on chain was compiled from exactly these files.

  python3 deployments/check-sourcify.py              every chain
  python3 deployments/check-sourcify.py 56 8453      some chains

Needs network access to sourcify.dev only. Standard library only.
"""
import glob, json, os, sys, time, urllib.error, urllib.request
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
API = "https://sourcify.dev/server/v2/contract/{chain}/{address}?fields=sources,compilation"


def fetch(chain, address):
    req = urllib.request.Request(API.format(chain=chain, address=address), headers={"User-Agent": "leaf-contracts-check"})
    for attempt in range(8):
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code != 429 or attempt == 7:
                raise
            time.sleep(int(e.headers.get("Retry-After") or 0) or 2 ** attempt)  # rate limited: back off and retry


def check(job):
    chain, proj, key, c = job
    tag = f"{chain} {proj}.{key} {c['address']}"
    try:
        d = fetch(chain, c["address"])
    except Exception as e:  # noqa: BLE001
        return tag, [f"Sourcify request failed: {e}"]
    errs = []
    # Runtime must be an exact match. Creation is too, except where Sourcify could not read the creation transaction
    # (contracts created by another contract on chains without trace support): then it is null, never a mismatch.
    if d.get("runtimeMatch") != "exact_match" or d.get("creationMatch") not in ("exact_match", None):
        errs.append(f"match creation={d.get('creationMatch')} runtime={d.get('runtimeMatch')}")
    note = "" if d.get("creationMatch") == "exact_match" else ", runtime only"
    fq = d["compilation"]["fullyQualifiedName"]
    want = c["source"].split("/", 1)[1] + ":" + c["contract"]
    if fq != want:
        errs.append(f"verified as {fq}, expected {want}")
    for path, src in d["sources"].items():
        local = os.path.join(ROOT, proj, path)
        if not os.path.exists(local):
            errs.append(f"missing locally: {proj}/{path}")
        elif open(local, "rb").read() != src["content"].encode():
            errs.append(f"differs: {proj}/{path}")
    return tag + f" ({len(d['sources'])} sources{note})", errs


def main():
    want = set(sys.argv[1:])
    jobs = []
    for f in sorted(glob.glob(os.path.join(ROOT, "deployments", "[0-9]*.json")), key=lambda p: int(os.path.basename(p)[:-5])):
        doc = json.load(open(f))
        chain = str(doc["chainId"])
        if want and chain not in want:
            continue
        for proj in ("launch", "vault", "funded"):
            for key, c in doc.get(proj, {}).items():
                jobs.append((chain, proj, key, c))
    bad = 0
    with ThreadPoolExecutor(max_workers=2) as pool:
        for tag, errs in pool.map(check, jobs):
            print(("ok   " if not errs else "FAIL ") + tag)
            for e in errs:
                print("     " + e)
            bad += bool(errs)
    print(f"{len(jobs) - bad}/{len(jobs)} contracts match")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
