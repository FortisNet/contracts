#!/usr/bin/env bash
# Start a local Stellar network in Docker, run live.mjs against it, and remove it.
# Needs Docker, Node.js 22+, Rust and the Stellar CLI 30+. Listens on 127.0.0.1:8000 only.
set -euo pipefail
cd "$(dirname "$0")"

IMAGE=stellar/quickstart@sha256:f71acf58972277966ca954ae24c8cec4c028b1dd7e0ee2d588d50e099e6ae14c
NAME=xfn-stellar-test

if docker inspect "$NAME" >/dev/null 2>&1; then
  echo "A container named $NAME already exists. Remove it first: docker rm -f $NAME" >&2
  exit 1
fi
work=$(mktemp -d)
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

[ -d ../../protocol/node_modules ] || (cd ../../protocol && npm ci --ignore-scripts)
# The resource limits of the public networks, so that a transaction too large for them fails here.
docker run -d --name "$NAME" -p 127.0.0.1:8000:8000 "$IMAGE" --local --limits testnet >/dev/null

echo "Waiting for the network..."
for _ in $(seq 1 90); do
  if curl -s -m 2 -X POST http://127.0.0.1:8000/rpc -H 'content-type: application/json' \
      -d '{"jsonrpc":"2.0","id":1,"method":"getHealth"}' | grep -q healthy &&
    curl -sf -m 2 http://127.0.0.1:8000/fee_stats >/dev/null &&
    curl -s -m 2 http://127.0.0.1:8000/friendbot | grep -qi addr; then ready=1; break; fi
  sleep 1
done
[ -n "${ready:-}" ] || { docker logs --tail 30 "$NAME" >&2; echo "The network did not start." >&2; exit 1; }

# A configuration directory of its own keeps the test's identities away from yours.
WORK="$work" XDG_CONFIG_HOME="$work/config" node live.mjs
