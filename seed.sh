#!/usr/bin/env bash
# Seed labelled demo data after deployment so judges see a live
# leaderboard: one profile, two receipts, one client approval.
# Both keys must be funded from the Onyx faucet first (gas only).
set -euo pipefail
cd "$(dirname "$0")"

ADDR="g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h"
CLIENT="g1ms8j3d9uhyskq3wjjsalemfg35ltalx377s4ke"
PKG="gno.land/r/${ADDR}/proofledger"
RPC="https://rpc.onyx.testnets.gno.land:443"
HOME_DIR="${GNOKEY_HOME:?set GNOKEY_HOME}"
PW_FILE="${GNOKEY_PASSWORD_FILE:?set GNOKEY_PASSWORD_FILE}"

REMOTE="$RPC"
if [ "${USE_RPC_PROXY:-0}" = "1" ]; then
  python3 rpc_proxy.py 26657 &
  PROXY_PID=$!
  trap 'kill $PROXY_PID 2>/dev/null || true' EXIT
  sleep 1
  REMOTE="http://127.0.0.1:26657"
fi

call() { # key func args...
  local key="$1" func="$2"; shift 2
  local argflags=()
  for a in "$@"; do argflags+=(-args "$a"); done
  gnokey maketx call \
    -home "$HOME_DIR" -insecure-password-stdin \
    -pkgpath "$PKG" -func "$func" "${argflags[@]}" \
    -gas-fee 20000ugnot -gas-wanted 10000000 \
    -broadcast -chainid onyx-1 -remote "$REMOTE" \
    "$key" < "$PW_FILE"
  sleep 2
}

call proofledger-deploy RegisterProfile "Raish (demo)" "SQL, Python, invoice extraction, data cleaning"
call proofledger-deploy CreateReceipt "$CLIENT" \
  "[demo] Invoice extraction - 200 PDFs to CSV" "invoice-extraction" \
  "sha256:demo-fingerprint-0001" "Totals checked per invoice; 9 faults caught and flagged" \
  200 9 true
call proofledger-deploy CreateReceipt "$CLIENT" \
  "[demo] Sales data cleaning - dedupe and reconcile" "data-cleaning" \
  "sha256:demo-fingerprint-0002" "50k rows deduped; revenue totals reconciled to source" \
  50000 312 true
call proofledger-client-demo ApproveReceipt 0 5

echo "Seeded. Leaderboard: https://onyx.testnets.gno.land/r/${ADDR}/proofledger"
