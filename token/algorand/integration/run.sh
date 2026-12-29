#!/usr/bin/env bash
# Start a private Algorand network of one node in Docker, run live.mjs against it, and remove it.
# Needs Docker and Node.js 22+. Listens on 127.0.0.1, ports 14001 and 14002 only.
set -euo pipefail
cd "$(dirname "$0")"

# go-algorand 5.1.2, the version the public networks run.
IMAGE=algorand/algod@sha256:6b42341b5b426cf68083a7292fd17e95dd4d14026918d6b8703c4f980018d0d5
NAME=xfn-algorand-test
# The node makes a block for each transaction, and its clock can be moved forward. The token only guards this node.
TOKEN=$(printf 'a%.0s' $(seq 64))

if docker inspect "$NAME" >/dev/null 2>&1; then
  echo "A container named $NAME already exists. Remove it first: docker rm -f $NAME" >&2
  exit 1
fi
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT

[ -d ../node_modules ] || (cd .. && npm ci --ignore-scripts)
[ -d ../../protocol/node_modules ] || (cd ../../protocol && npm ci --ignore-scripts)
# Everything it writes is in memory.
docker run -d --name "$NAME" --tmpfs /algod:size=1g,mode=1777 --tmpfs /home/algorand:mode=1777 --entrypoint sh -p 127.0.0.1:14001:8080 -p 127.0.0.1:14002:7833 -e DEV_MODE=1 -e START_KMD=1 \
  -e TOKEN="$TOKEN" -e ADMIN_TOKEN="$TOKEN" -e KMD_TOKEN="$TOKEN" "$IMAGE" \
  -c 'mkdir -p /algod/data && exec /node/run/run.sh' >/dev/null

echo "Waiting for the network..."
for _ in $(seq 1 90); do
  if curl -sf -m 2 http://127.0.0.1:14001/ready >/dev/null &&
    curl -sf -m 2 -H "X-KMD-API-Token: $TOKEN" http://127.0.0.1:14002/v1/wallets >/dev/null; then ready=1; break; fi
  [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = true ] || break
  sleep 1
done
[ -n "${ready:-}" ] || { docker logs --tail 30 "$NAME" >&2; echo "The network did not start." >&2; exit 1; }

# The hub's test uses this network with a script of its own.
TOKEN="$TOKEN" node "${1:-live.mjs}"
