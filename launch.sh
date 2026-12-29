#!/bin/bash
# Launch steps for Ink mainnet. Run them yourself, one at a time, and check each before the next.
#
#   bash launch.sh <rehearsal|launch> <step>
#   steps: deploy, art, seed, open, wake, verify, status
#
# The deployer key stays in Foundry's encrypted keystore. Create it once with
#   cast wallet import cachalot-rehearsal --interactive     (or cachalot-launch)
# Forge asks for the keystore password on every step that sends.
#
# Env for deploy: TREASURY (the wallet that receives the 3% fee). For seed: START_TICK.
# Addresses are saved in deployments/<mode>.env after deploy.
set -euo pipefail
cd "$(dirname "$0")"

MODE=${1:?rehearsal or launch}
STEP=${2:?step}
RPC=${RPC:-https://rpc-gel.inkonchain.com}
ART_HASH=0xf877defdd42fee6d7a0d09c9b6b3893ad1b80df4adb6bf3a3735fe27b193bc23
POOL_MANAGER=0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32
ENTROPY=0xD458261E832415CFd3BAE5E416FdF3230ce6F134

case $MODE in
  rehearsal) ACCOUNT=${ACCOUNT:-cachalot-rehearsal}; DEPLOY=script/MainnetRehearsal.s.sol:RehearsalDeploy
             TOKEN_SRC=script/MainnetRehearsal.s.sol:CachalotTokenRehearsal
             ART_SRC=script/MainnetRehearsal.s.sol:CachalotArtRehearsal
             WHALES_SRC=script/MainnetRehearsal.s.sol:CachalotWhalesRehearsal ;;
  launch)    ACCOUNT=${ACCOUNT:-cachalot-launch}; DEPLOY=script/Deploy.s.sol:Deploy
             TOKEN_SRC=src/CachalotToken.sol:CachalotToken
             ART_SRC=src/CachalotArt.sol:CachalotArt
             WHALES_SRC=src/CachalotWhales.sol:CachalotWhales ;;
  *) echo "mode must be rehearsal or launch"; exit 1 ;;
esac

[ "$(cast chain-id --rpc-url $RPC)" = 57073 ] || { echo "RPC is not Ink mainnet"; exit 1; }
if [ -n "${PK_FILE:-}" ]; then
  # key in a plain file, for the rehearsal wallet only
  ANVIL_KEY=$(cat "$PK_FILE")
fi
if [ -n "${ANVIL_KEY:-}" ]; then
  # local fork test only: anvil --fork-url ink, then RPC=http://127.0.0.1:8545 ANVIL_KEY=<anvil key>
  SENDER=$(cast wallet address --private-key "$ANVIL_KEY"); AUTH="--private-key $ANVIL_KEY"
else
  SENDER=$(cast wallet address --account "$ACCOUNT"); AUTH="--account $ACCOUNT"
fi
FILE=deployments/$MODE.env
mkdir -p deployments
[ -f "$FILE" ] && source "$FILE"
F="--rpc-url $RPC $AUTH --sender $SENDER"
C="--rpc-url $RPC $AUTH"

need() { for v in "$@"; do [ -n "${!v:-}" ] || { echo "missing $v (run deploy first, or set it)"; exit 1; }; done; }
eth() { cast from-wei "$(cast balance "$1" --rpc-url $RPC)"; }

case $STEP in
  deploy)
    [ -f "$FILE" ] && { echo "$FILE exists: already deployed. Move it away to deploy again."; exit 1; }
    need TREASURY
    echo "deployer $SENDER  balance $(eth $SENDER) ETH  treasury $TREASURY"
    TREASURY=$TREASURY forge script $DEPLOY $F --broadcast --slow | tee deployments/$MODE-deploy.log
    {
      echo "TREASURY=$TREASURY"
      echo "DEPLOYER=$SENDER"
      for k in token art whales hook; do
        echo "$(echo $k | tr a-z A-Z)=$(grep -E "^\s+$k\s+0x" deployments/$MODE-deploy.log | awk '{print $2}')"
      done
    } > "$FILE"
    cat "$FILE" ;;
  art)
    need ART
    ART=$ART forge script script/Deploy.s.sol:ResumeArt $F --broadcast --slow   # safe to run again after an interruption
    [ "$(cast call $ART 'artHash()(bytes32)' --rpc-url $RPC)" = $ART_HASH ] && echo "art hash matches" || { echo "ART HASH DIFFERS"; exit 1; } ;;
  seed)
    need TOKEN WHALES START_TICK
    [ "$(cast call $WHALES 'artLocked()(bool)' --rpc-url $RPC)" = true ] || { echo "art not locked: run the art step first"; exit 1; }
    TOKEN=$TOKEN START_TICK=$START_TICK forge script script/Deploy.s.sol:Seed $F --broadcast --slow
    echo "START_TICK=$START_TICK" >> "$FILE" ;;
  open)
    need TOKEN
    cast send $TOKEN 'openTrading()' $C
    echo "OPENED_AT=$(date -u +%s)" >> "$FILE" ;;
  wake)
    need WHALES OPENED_AT
    WAIT=$(( OPENED_AT + 600 - $(date -u +%s) ))
    [ $WAIT -le 0 ] || { echo "the contract allows wake in $WAIT seconds"; exit 1; }
    cast send $WHALES 'wake()' $C ;;
  verify)
    need TOKEN ART WHALES HOOK DEPLOYER TREASURY
    V="--chain 57073 --verifier sourcify --watch --compiler-version 0.8.39"
    forge verify-contract $TOKEN $TOKEN_SRC $V --constructor-args "$(cast abi-encode 'c(address)' $DEPLOYER)"
    forge verify-contract $ART $ART_SRC $V --constructor-args "$(cast abi-encode 'c(address)' $DEPLOYER)"
    forge verify-contract $WHALES $WHALES_SRC $V --constructor-args \
      "$(cast abi-encode 'c(address,address,address,address,address)' $DEPLOYER $TREASURY $TOKEN $ART $ENTROPY)"
    forge verify-contract $HOOK src/CachalotHook.sol:CachalotHook $V --constructor-args \
      "$(cast abi-encode 'c(address,address,address,address)' $POOL_MANAGER $TOKEN $WHALES $DEPLOYER)" ;;
  status)
    need TOKEN WHALES
    echo "name          $(cast call $TOKEN 'name()(string)' --rpc-url $RPC)"
    echo "deployer      $SENDER  $(eth $SENDER) ETH"
    echo "deployer bal  $(cast call $TOKEN 'balanceOf(address)(uint256)' $SENDER --rpc-url $RPC) tokens (must be 0)"
    echo "token itself  $(cast call $TOKEN 'balanceOf(address)(uint256)' $TOKEN --rpc-url $RPC) tokens (0 after seed)"
    echo "in pool       $(cast call $TOKEN 'balanceOf(address)(uint256)' $POOL_MANAGER --rpc-url $RPC)"
    echo "liquidity     $(cast call $TOKEN 'seededLiquidity()(uint128)' --rpc-url $RPC)"
    echo "opened at     $(cast call $TOKEN 'tradingOpenedAt()(uint256)' --rpc-url $RPC)"
    echo "whales ETH    $(eth $WHALES)"
    echo "art hash      $(cast call ${ART:-0x0} 'artHash()(bytes32)' --rpc-url $RPC 2>/dev/null || echo -)" ;;
  *) echo "unknown step $STEP"; exit 1 ;;
esac
