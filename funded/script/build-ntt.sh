#!/usr/bin/env bash
# Builds Wormhole NTT's contracts with NTT's own release settings (solc 0.8.19, via_ir) into out-ntt/.
# DeploySpoke and the spoke fork tests deploy from these artifacts. Takes about a minute.
set -euo pipefail
cd "$(dirname "$0")/.."
FOUNDRY_PROFILE=ntt forge build
for f in NttManager.sol/NttManager.json WormholeTransceiver.sol/WormholeTransceiver.json ERC1967Proxy.sol/ERC1967Proxy.json; do
  test -f "out-ntt/$f" || { echo "missing out-ntt/$f" >&2; exit 1; }
done
echo "NTT artifacts ready in out-ntt/"
