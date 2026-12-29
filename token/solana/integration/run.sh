#!/usr/bin/env bash
# Start a Solana validator on this machine, run live.mjs against it, and stop it.
# Needs Node.js 22+ and the Solana CLI 4.4.2. Uses ports 8899, 8900 and 9900. Metaplex's metadata program is not part
# of a new network, so this downloads it from the main one.
set -euo pipefail
cd "$(dirname "$0")"

if curl -s -o /dev/null --max-time 2 http://127.0.0.1:8899/health; then
  echo "Something already listens on port 8899" >&2
  exit 1
fi
[ -d ../node_modules ] || (cd .. && npm ci --ignore-scripts)
[ -d ../../protocol/node_modules ] || (cd ../../protocol && npm ci --ignore-scripts)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for attempt in 1 2 3 4 5; do
  solana program dump --url "${SOLANA_MAINNET_RPC_URL:-https://api.mainnet-beta.solana.com}" \
    metaqbxxUerdq28cj1RbAWkYQm3ybzjb6a8bt518x1s "$work/metadata.so" && break
  [ "$attempt" -lt 5 ] || { echo "Could not download the metadata program" >&2; exit 1; }
  sleep $((attempt * 5))
done
WORK="$work" node live.mjs
