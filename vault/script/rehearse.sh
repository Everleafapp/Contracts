#!/usr/bin/env bash
# Fork rehearsal: anvil --fork-url <chain>, deploy the factory with script/Deploy.s.sol from an unlocked anvil test
# account, then script/rehearsal.mjs runs the vault life cycle relayed by a separate test account.
# Never touches a real key or broadcasts to a real chain.
#   script/rehearse.sh elysium | bsc
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
  elysium) UP=https://rpc.elysium.kinetiq.xyz; ID=99901 ;;
  bsc) UP=https://bsc-dataseed.bnbchain.org; ID=56 ;;
  *) echo "usage: $0 elysium|bsc" >&2; exit 2 ;;
esac
PORT=${PORT:-8547}
RPC=http://127.0.0.1:$PORT
mkdir -p deployments/rehearsal
LOG=$(mktemp)
TMP=$(mktemp -d)
export READY_FILE=$TMP/ready GO_FILE=$TMP/go ACCOUNTS_FILE=$TMP/accounts.json
ANVIL=""
DRIVER=""
trap 'kill $ANVIL $DRIVER 2>/dev/null || true; rm -rf "$TMP"; grep -iE "panic|error|thread" "$LOG" | head -5 >&2; rm -f "$LOG"' EXIT

# 1. The driver builds every tree first (about 2 minutes), then waits: the fork is created only after that, because
#    public RPCs prune old state quickly (BNB Chain: about a minute) and anvil then fails on missing trie nodes.
node script/rehearsal.mjs "$RPC" deployments/rehearsal/$ID-factory.json deployments/rehearsal/$ID.json "$UP" &
DRIVER=$!
while [ ! -f "$READY_FILE" ]; do
  kill -0 $DRIVER 2>/dev/null || { echo "driver died" >&2; exit 1; }
  sleep 1
done

# Base fee 0 so transactions can pay exactly the live chain gas price (read from the real RPC by the driver).
anvil --fork-url "$UP" --port "$PORT" --base-fee 0 --silent >"$LOG" 2>&1 &
ANVIL=$!
for _ in $(seq 1 60); do
  if cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then break; fi
  sleep 1
done
[ "$(cast chain-id --rpc-url "$RPC")" = "$ID" ] || { echo "fork did not come up as chain $ID" >&2; exit 1; }

# Fresh random addresses, impersonated and funded on the fork. Not anvil's well-known default accounts: on both
# mainnets those carry an EIP-7702 delegation to a sweeper contract, which forwards any coin sent to them.
fresh() { python3 -c 'import secrets; print("0x" + secrets.token_hex(20))'; }
DEPLOYER=$(fresh); RELAYER=$(fresh); OLD_WALLET=$(fresh)
for a in "$DEPLOYER" "$RELAYER" "$OLD_WALLET"; do
  cast rpc anvil_impersonateAccount "$a" --rpc-url "$RPC" >/dev/null
  cast rpc anvil_setBalance "$a" 0x56bc75e2d63100000 --rpc-url "$RPC" >/dev/null # 100 coins
  [ "$(cast code "$a" --rpc-url "$RPC")" = "0x" ] || { echo "fresh account has code?" >&2; exit 1; }
done
printf '{"DEPLOYER":"%s","RELAYER":"%s","OLD_WALLET":"%s"}' "$DEPLOYER" "$RELAYER" "$OLD_WALLET" >"$ACCOUNTS_FILE"
DEPLOY_OUT=deployments/rehearsal/$ID-factory.json forge script script/Deploy.s.sol \
  --rpc-url "$RPC" --broadcast --unlocked --sender "$DEPLOYER" --slow 2>&1 | grep -E "factory|implementation|chain|ONCHAIN|Error" || true
rm -rf broadcast/Deploy.s.sol/$ID # fork-only broadcast log: keep the repo free of fake "mainnet" runs
touch "$GO_FILE"
wait $DRIVER
