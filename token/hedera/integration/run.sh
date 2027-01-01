#!/usr/bin/env bash
# Start one local Hedera consensus node in Docker, run live.mjs against it, and remove it.
# Needs Docker (about 3 GB of memory), Node.js 22+, npm and Foundry. Listens on 127.0.0.1 only.
set -euo pipefail
cd "$(dirname "$0")"

IMAGE=gcr.io/hedera-registry/consensus-node:0.78.1
# Supplies the node's configuration and its well-known development keys.
CONFIG_PACKAGE=@hashgraph/hedera-local@2.40.2
NAME=xfn-hedera-test
APP=/opt/hgcapp/services-hedera/HapiApp2.0

work=$(mktemp -d)
cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  # On Linux, files the container wrote here belong to root. That must not fail a run that passed.
  rm -rf "$work" 2>/dev/null || echo "Left $work behind: some of its files belong to root." >&2
}

if docker inspect "$NAME" >/dev/null 2>&1; then
  rm -rf "$work"
  echo "A container named $NAME already exists. Remove it first: docker rm -f $NAME" >&2
  exit 1
fi
trap cleanup EXIT

[ -d ../node_modules ] || (cd .. && npm ci --ignore-scripts)
(cd "$work" && npm pack --silent "$CONFIG_PACKAGE" >/dev/null && tar xzf ./*.tgz)
config="$work/package/compose-network/network-node"

docker run -d --name "$NAME" --user root --memory 5g -p 127.0.0.1:50211:50211 \
  -e JAVA_HEAP_MIN=256m -e JAVA_HEAP_MAX=2g -e CONSENSUS_NODE_ID=0 \
  -e JAVA_OPTS="-XX:+UnlockExperimentalVMOptions -XX:+UseZGC" \
  -v "$config/data/config:$APP/data/config" -v "$config/data/config:/opt/hgcapp/data/config" \
  -v "$config/data/keys:$APP/data/keys" \
  -v "$config/genesis-network.json:$APP/data/config/genesis-network.json" \
  -v "$config/config.txt:$APP/config.txt" -v "$config/settings.txt:$APP/settings.txt" \
  -v "$config/log4j2.xml:$APP/log4j2.xml" \
  -v "$config/hedera.crt:$APP/hedera.crt" -v "$config/hedera.key:$APP/hedera.key" \
  "$IMAGE" >/dev/null

echo "Waiting for the node..."
for _ in $(seq 1 90); do
  if docker exec "$NAME" grep -q 'is ACTIVE' "$APP/output/hgcaa.log" 2>/dev/null; then ready=1; break; fi
  sleep 1
done
[ -n "${ready:-}" ] || { docker logs --tail 30 "$NAME" >&2; echo "The node did not start." >&2; exit 1; }

HEDERA_OPERATOR_KEY=$(sed -n 's/^RELAY_OPERATOR_KEY_MAIN=//p' "$work/package/.env") node live.mjs
