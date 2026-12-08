#!/usr/bin/env bash
# Starts three local anvil nodes (A: chain 1001, B: chain 1002, R: registry ledger 1000),
# deploys with Foundry scripts and wires the domains. Leaves the nodes running.
#   MODE=lock|burn   GUARDS=0..127 (127 = guarded model G, 71 = baseline B)
# Stop the nodes with: pkill -f "anvil --port 854"
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"

MODE=${MODE:-burn}
GUARDS=${GUARDS:-127}
MNEMONIC="test test test test test test test test test test test junk"
# anvil development accounts (public test keys): 0 admin, 1-4 holders, 5-7 committee, 8 registrar
DEPLOYER_PK=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80
acct() { cast wallet address --mnemonic "$MNEMONIC" --mnemonic-index "$1"; }
HOLDERS="$(acct 1),$(acct 2),$(acct 3),$(acct 4)"
COMMITTEE="$(acct 5),$(acct 6),$(acct 7)"
REGISTRAR="$(acct 8)"

declare -A PORT=([A]=8545 [B]=8546 [R]=8547)
declare -A CID=([A]=1001 [B]=1002 [R]=1000)
mkdir -p deployments results/logs
for r in A B R; do
  if ! cast chain-id --rpc-url "http://127.0.0.1:${PORT[$r]}" >/dev/null 2>&1; then
    anvil --port "${PORT[$r]}" --chain-id "${CID[$r]}" --mnemonic "$MNEMONIC" --hardfork cancun --prune-history 64 --silent \
      > "results/logs/anvil_$r.log" 2>&1 &
    for _ in $(seq 1 50); do cast chain-id --rpc-url "http://127.0.0.1:${PORT[$r]}" >/dev/null 2>&1 && break; sleep 0.1; done
  fi
done

export MODE GUARDS DEPLOYER_PK HOLDERS COMMITTEE REGISTRAR THRESHOLD=2
for r in R A B; do
  ROLE=$r forge script script/Deploy.s.sol:Deploy --rpc-url "http://127.0.0.1:${PORT[$r]}" --broadcast --slow -q
done
for r in A B R; do
  ROLE=$r forge script script/Wire.s.sol:Wire --rpc-url "http://127.0.0.1:${PORT[$r]}" --broadcast --slow -q
done
echo "deployed (MODE=$MODE GUARDS=$GUARDS):"
for r in R A B; do echo "  $r: $(tr -d '\n' < deployments/$r.json)"; done
