#!/usr/bin/env bash
# Deploy ProofLedger to the Onyx testnet (chain onyx-1).
#
# Prerequisites:
#   - gno/gnokey v1.9.0 on PATH, GNOROOT set to a matching source tree
#   - deployer key funded from https://faucet.gno.land (Onyx, hCaptcha)
#   - GNOKEY_HOME: gnokey home dir containing the deployer key
#   - GNOKEY_PASSWORD_FILE: file containing the key passphrase (mode 600)
#
# Proxy note: gnokey's RPC client ignores HTTP(S)_PROXY env vars. On
# networks that require an egress proxy, set USE_RPC_PROXY=1 to route
# gnokey through rpc_proxy.py on 127.0.0.1:26657, which forwards to the
# public RPC honoring the proxy environment.
set -euo pipefail
cd "$(dirname "$0")"

ADDR="g1dn4v7wmpf7duwyr3tz99jxe9ahccfej7nrek4h"
PKG="gno.land/r/${ADDR}/proofledger"
RPC="https://rpc.onyx.testnets.gno.land:443"
KEY="${GNOKEY_NAME:-proofledger-deploy}"
HOME_DIR="${GNOKEY_HOME:?set GNOKEY_HOME}"
PW_FILE="${GNOKEY_PASSWORD_FILE:?set GNOKEY_PASSWORD_FILE}"

echo "== tests + lint (deploy only on green; paths are immutable) =="
gno fmt -w .
gno lint .
gno test .

echo "== balance check =="
BAL=$(curl -s --max-time 20 "${RPC%:443}/abci_query?path=%22bank/balances/${ADDR}%22" \
  | python3 -c "import json,sys,base64; d=json.load(sys.stdin); print(base64.b64decode(d['result']['response']['ResponseBase']['Data']).decode())")
echo "balance: ${BAL:-<empty>}"
if [ -z "$BAL" ] || [ "$BAL" = '""' ]; then
  echo "ERROR: deployer has no testnet GNOT. Claim at https://faucet.gno.land (Onyx) for ${ADDR}" >&2
  exit 1
fi

REMOTE="$RPC"
if [ "${USE_RPC_PROXY:-0}" = "1" ]; then
  python3 rpc_proxy.py 26657 &
  PROXY_PID=$!
  trap 'kill $PROXY_PID 2>/dev/null || true' EXIT
  sleep 1
  REMOTE="http://127.0.0.1:26657"
fi

echo "== deploy ${PKG} =="
gnokey maketx addpkg \
  -home "$HOME_DIR" \
  -insecure-password-stdin \
  -pkgpath "$PKG" \
  -pkgdir . \
  -gas-fee 100000ugnot -gas-wanted 50000000 \
  -broadcast -chainid onyx-1 \
  -remote "$REMOTE" \
  "$KEY" < "$PW_FILE"

echo "== verify: wait for package to go live, then read Render =="
sleep 5
curl -s --max-time 20 "https://onyx.testnets.gno.land/r/${ADDR}/proofledger" -o /dev/null -w "gnoweb HTTP %{http_code}\n"
echo "Live: https://onyx.testnets.gno.land/r/${ADDR}/proofledger"
