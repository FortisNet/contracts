#!/usr/bin/env bash
# The hub with a real chain on each side: an Algorand node in Docker, the hub on one EVM node, a third chain on another.
# Needs Docker, Foundry and Node.js 22+. Uses ports 14001, 14002, 8545 and 8546 on this machine only.
set -euo pipefail
cd "$(dirname "$0")"

for port in 8545 8546; do
  if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$port"; then echo "Something already listens on port $port" >&2; exit 1; fi
done
(cd .. && forge build --skip test --quiet)
for project in algorand protocol; do
  [ -d "../../$project/node_modules" ] || (cd "../../$project" && npm ci --ignore-scripts)
done
nodes=()
trap 'kill "${nodes[@]}" 2>/dev/null || true' EXIT
# The contracts' sizes and the block's gas are limited as on a public network.
anvil --port 8545 --chain-id 31337 --silent & nodes+=($!)
anvil --port 8546 --chain-id 31338 --silent & nodes+=($!)
../../algorand/integration/run.sh "$PWD/live.mjs"
