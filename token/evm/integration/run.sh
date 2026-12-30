#!/usr/bin/env bash
# Two live tests of the hub, one after the other, each on new networks:
#   direct   two hubs on two EVM nodes, connected directly
#   live     the hub with a real chain on each side: an Algorand node in Docker, and a third chain on another EVM node
# Name one to run only that. Needs Foundry and Node.js 22+, and Docker for the second.
# Uses ports 8545, 8546, 14001 and 14002 on this machine only.
set -euo pipefail
cd "$(dirname "$0")"

case "${1:-all}" in all | direct | live) ;; *) echo "Usage: $0 [direct | live]" >&2; exit 1 ;; esac
for port in 8545 8546; do
  if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$port"; then echo "Something already listens on port $port" >&2; exit 1; fi
done
(cd .. && forge build --skip test --quiet)
for project in algorand protocol; do
  [ -d "../../$project/node_modules" ] || (cd "../../$project" && npm ci --ignore-scripts)
done
nodes=()
stop() {
  [ "${#nodes[@]}" -eq 0 ] || { kill "${nodes[@]}" && wait "${nodes[@]}"; } 2>/dev/null || true
  nodes=()
}
trap stop EXIT
# The contracts' sizes and the block's gas are limited as on a public network.
start() {
  anvil --port 8545 --chain-id 31337 --silent & nodes+=($!)
  anvil --port 8546 --chain-id 31338 --silent & nodes+=($!)
  for port in 8545 8546; do
    for _ in $(seq 1 50); do curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$port" && break; sleep 0.2; done
  done
}
if [ "${1:-all}" != live ]; then
  start
  node direct.mjs
  stop
fi
if [ "${1:-all}" != direct ]; then
  start
  ../../algorand/integration/run.sh "$PWD/live.mjs"
fi
