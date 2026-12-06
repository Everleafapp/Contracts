#!/usr/bin/env bash
# Fork rehearsal: runs the real deploy scripts with --broadcast against a local anvil fork of a live chain, then
# writes what happened to deployments/rehearsal/<chain>.json. No key is used (anvil impersonates the senders) and
# nothing reaches the live network.
#   script/rehearse.sh base     (Uniswap v4)
#   script/rehearse.sh bsc      (PancakeSwap Infinity)
set -euo pipefail
cd "$(dirname "$0")/.."
CHAIN=${1:?base or bsc}
PORT=${PORT:-8546}
RPC="http://127.0.0.1:$PORT"
case "$CHAIN" in
  base)
    FORK=https://mainnet.base.org; CORE=0xbebdb6C8ddC678FfA9f8748f85C815C556Dd8ac6
    WRAPPED=0x4200000000000000000000000000000000000006; DEX=v4
    POOL_MANAGER=0x498581fF718922c3f8e6A244956aF099B2652b2b; POSM=0x7C5f5A4bBd8fD63184577525326123B519429bDc
    PERMIT2=0x000000000022D473030F116dDEE9F6B43aC78BA3; FEE=3000; SPACING=60; PRICE=2000000000000; QUOTE_AMOUNT=2000000000000000000 ;;
  bsc)
    FORK=https://bsc-dataseed.bnbchain.org; CORE=0x98f3c9e6E3fAce36bAAd05FE09d375Ef1464288B
    WRAPPED=0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c; DEX=infinity
    CL=0xa0FfB9c1CE1Fe56963B0321B32E7A0302114058b; VAULT=0x238a358808379702088667322f80aC48bAd5e6c4
    POSM=0x55f4c8abA71A1e923edC303eb4fEfF14608cC226; PERMIT2=0x31c2F6fcFf4F8759b3Bd5Bf0e1084A055615c768
    FEE=2500; SPACING=50; PRICE=10000000000000; QUOTE_AMOUNT=10000000000000000000 ;;
  *) echo "unknown chain" >&2; exit 1 ;;
esac

# Rehearsal roles: fixed, keyless addresses (anvil impersonates them).
DEPLOYER=0x00000000000000000000000000000000000De910
ADMIN=0x000000000000000000000000000000000000Ad31
TREASURY=0x0000000000000000000000000000000000007e55
ATTESTER=0x000000000000000000000000000000000000a77e

test -f out-ntt/NttManager.sol/NttManager.json || script/build-ntt.sh
mkdir -p deployments/rehearsal/logs
anvil --fork-url "$FORK" --port "$PORT" --auto-impersonate --silent > deployments/rehearsal/logs/anvil-$CHAIN.log 2>&1 &
ANVIL=$!
trap 'kill $ANVIL 2>/dev/null || true' EXIT
for i in $(seq 1 60); do cast block-number --rpc-url "$RPC" >/dev/null 2>&1 && break; sleep 1; done
BLOCK=$(cast block-number --rpc-url "$RPC")
for a in $DEPLOYER $ADMIN $TREASURY; do cast rpc --rpc-url "$RPC" anvil_setBalance $a 0x56BC75E2D63100000 >/dev/null; done

LOG=deployments/rehearsal/logs/$CHAIN.log
: > "$LOG"
run() { forge script "$@" --rpc-url "$RPC" --broadcast --unlocked --slow >> "$LOG" 2>&1; }

echo "1/4 spoke (LeafMirror + NTT manager + transceiver)"
WORMHOLE_CORE=$CORE OUTBOUND_LIMIT_LEAF=1000000 INBOUND_LIMIT_LEAF=2000000 OWNER=$ADMIN \
  run script/DeploySpoke.s.sol --sender $DEPLOYER
SPOKE=$(ls -t broadcast/DeploySpoke.s.sol/*/run-latest.json | head -1)
LEAF=$(python3 -c "import json,sys; j=json.load(open('$SPOKE')); print([t['contractAddress'] for t in j['transactions'] if t.get('contractName')=='LeafMirror'][0])")
MANAGER=$(cast call --rpc-url "$RPC" $LEAF "minter()(address)")

echo "2/4 LEAF arrives as if bridged (fork only: the manager is impersonated to mint)"
cast rpc --rpc-url "$RPC" anvil_setBalance $MANAGER 0xDE0B6B3A7640000 >/dev/null
cast send --rpc-url "$RPC" --unlocked --from $MANAGER $LEAF "mint(address,uint256)" $TREASURY 5000000000000000000000000 >> "$LOG"

echo "3/4 funded stack + locker"
if [ "$DEX" = v4 ]; then DEXENV="POOL_MANAGER=$POOL_MANAGER"; else DEXENV="CL_POOL_MANAGER=$CL VAULT=$VAULT"; fi
env ADMIN=$ADMIN TREASURY=$TREASURY ATTESTER=$ATTESTER BASE=$WRAPPED STAKE_TOKEN=$LEAF DEX=$DEX WRAPPED_NATIVE=$WRAPPED $DEXENV \
  forge script script/DeployFunded.s.sol --sender $DEPLOYER --rpc-url "$RPC" --broadcast --unlocked --slow >> "$LOG" 2>&1
FUNDED=$(ls -t broadcast/DeployFunded.s.sol/*/run-latest.json | head -1)
LOCKER=$(python3 -c "import json; j=json.load(open('$FUNDED')); print([t['contractAddress'] for t in j['transactions'] if t.get('contractName')=='LeafLpLocker'][0])")

echo "4/4 seed LEAF/native full range, LP NFT to the locker"
if [ "$DEX" = v4 ]; then
  POSITION_MANAGER=$POSM PERMIT2=$PERMIT2 LEAF=$LEAF FEE=$FEE TICK_SPACING=$SPACING LEAF_PRICE_E18=$PRICE \
  LEAF_AMOUNT=1000000000000000000000000 QUOTE_AMOUNT=$QUOTE_AMOUNT LOCKER=$LOCKER run script/SeedPoolV4.s.sol --sender $TREASURY
  SEED=$(ls -t broadcast/SeedPoolV4.s.sol/*/run-latest.json | head -1)
else
  CL_POSITION_MANAGER=$POSM PERMIT2=$PERMIT2 LEAF=$LEAF FEE=$FEE TICK_SPACING=$SPACING LEAF_PRICE_E18=$PRICE \
  LEAF_AMOUNT=1000000000000000000000000 QUOTE_AMOUNT=$QUOTE_AMOUNT LOCKER=$LOCKER run script/SeedPoolInfinity.s.sol --sender $TREASURY
  SEED=$(ls -t broadcast/SeedPoolInfinity.s.sol/*/run-latest.json | head -1)
fi
NEXT=$(cast call --rpc-url "$RPC" $POSM "nextTokenId()(uint256)" | awk '{print $1}')
NFT=$((NEXT-1))
NFT_OWNER=$(cast call --rpc-url "$RPC" $POSM "ownerOf(uint256)(address)" $NFT)

python3 script/rehearsal-record.py "$CHAIN" "$BLOCK" "$SPOKE" "$FUNDED" "$SEED" "$RPC" "$LEAF" "$MANAGER" "$LOCKER" "$NFT" "$NFT_OWNER"
echo "wrote deployments/rehearsal/$CHAIN.json"
