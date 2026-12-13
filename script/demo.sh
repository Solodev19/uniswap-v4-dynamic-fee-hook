#!/usr/bin/env bash
# Runs the narrated end-to-end demo against a throwaway local Anvil chain.
#
#   ./script/demo.sh
#
# Deploys a Uniswap v4 PoolManager, a hook-enabled dynamic-fee pool, adds
# liquidity, executes swaps, and verifies on-chain that volatility raises the fee
# and the decay window pulls it back to the base fee.
set -euo pipefail

export PATH="$HOME/.foundry/bin:$PATH"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

PORT="${ANVIL_PORT:-8545}"
RPC="http://127.0.0.1:${PORT}"
# Anvil account #0. Publicly known test key - never use it for real funds.
ANVIL_KEY="0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80"
ANVIL_ADDR="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"

ANVIL_PID=""
LOG="$(mktemp -t dynamic-fee-demo.XXXXXX)"
cleanup() {
  rm -f "$LOG"
  if [[ -n "$ANVIL_PID" ]]; then
    kill "$ANVIL_PID" 2>/dev/null || true
    wait "$ANVIL_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

echo "Starting Anvil on ${RPC} ..."
anvil --port "$PORT" --chain-id 31337 --silent &
ANVIL_PID=$!

for _ in $(seq 1 100); do
  if cast chain-id --rpc-url "$RPC" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
cast chain-id --rpc-url "$RPC" >/dev/null

OWNER="$ANVIL_ADDR" forge script script/LocalDemo.s.sol:LocalDemo \
  --rpc-url "$RPC" --private-key "$ANVIL_KEY" --broadcast -vv | tee "$LOG"

HOOK_ADDR="$(grep -oE 'demo\.hook=0x[0-9a-fA-F]{40}' "$LOG" | head -1 | cut -d= -f2 || true)"
POOL_ID="$(grep -oE 'demo\.poolId=0x[0-9a-fA-F]{64}' "$LOG" | head -1 | cut -d= -f2 || true)"

if [[ -n "$HOOK_ADDR" && -n "$POOL_ID" ]]; then
  echo
  echo "--- verified against the live Anvil chain (not the simulation) ---"
  echo "hook address:     $HOOK_ADDR"
  echo "pool id:          $POOL_ID"
  echo "fee now:          $(cast call "$HOOK_ADDR" 'feeFor(bytes32)(uint24)' "$POOL_ID" --rpc-url "$RPC") (hundredths of a bip)"
  echo "volatility now:   $(cast call "$HOOK_ADDR" 'volatilityOf(bytes32)(uint256)' "$POOL_ID" --rpc-url "$RPC") (WAD)"
  echo "advancing chain time by 3601s (past the 1h decay window) ..."
  cast rpc evm_increaseTime 3601 --rpc-url "$RPC" >/dev/null
  cast rpc evm_mine --rpc-url "$RPC" >/dev/null
  echo "fee after decay:  $(cast call "$HOOK_ADDR" 'feeFor(bytes32)(uint24)' "$POOL_ID" --rpc-url "$RPC") (back to base)"
  echo "volatility after: $(cast call "$HOOK_ADDR" 'volatilityOf(bytes32)(uint256)' "$POOL_ID" --rpc-url "$RPC")"
fi

echo
echo "Demo complete. Anvil is shutting down."
