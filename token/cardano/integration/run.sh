#!/usr/bin/env bash
# Start a Cardano network of one node on this machine, run live.mjs against it, and stop it.
# Needs Node.js 22+, unzip and Aiken 1.1.24 (`aiken` on the PATH, or its path in AIKEN). Uses ports 1337, 1442, 3001,
# 6060, 8090, 10000, 12798 and 14447. The first run downloads the network's programs, about 400 MB, to CACHE.
set -euo pipefail
cd "$(dirname "$0")"

AIKEN=${AIKEN:-aiken}
# A short path: the node's socket is a file below it, and such names are limited to about 100 characters.
CACHE=${CACHE:-/tmp/xfn-cardano}
VERSION=0.12.0
# The version Yaci DevKit 0.12.0 runs. On an Apple processor it uses the build for Intel too.
NODE_VERSION=11.0.1
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) PLATFORM=macos-ARM64 SHA256=2b26260c01d4744802e7d4bb29ec9eaf344cd1342344412cd47e74c1139a350b NODE=macos-amd64 NODE_SHA256=4c40e5184a7dc56083adbad160830d7a379979bf9fc594e51ddbc4d28e0e5911 ;;
  Linux-x86_64) PLATFORM=linux-X64 SHA256=10d1b2edea4cfef11188c0a4ab7033ff0bc743bb031d7cb28667c9e857e57eee NODE=linux-amd64 NODE_SHA256=40e88a543564251338c4888ef79fde51d2306c18b48ac308c9eab3220e3a13f0 ;;
  *) echo "Yaci DevKit has no build for this machine" >&2; exit 1 ;;
esac

case "$("$AIKEN" --version)" in
  "aiken v1.1.24"*) ;;
  *) echo "Aiken 1.1.24 is needed: another version compiles other scripts" >&2; exit 1 ;;
esac
if curl -s -o /dev/null --max-time 2 http://127.0.0.1:1337/health; then
  echo "Something already listens on port 1337" >&2
  exit 1
fi

mkdir -p "$CACHE"
if [ ! -x "$CACHE/yaci-cli-$VERSION/yaci-cli" ]; then
  curl -fsSL -o "$CACHE/yaci.zip" \
    "https://github.com/bloxbean/yaci-devkit/releases/download/v$VERSION/yaci-cli-$VERSION-$PLATFORM.zip"
  echo "$SHA256  $CACHE/yaci.zip" | shasum -a 256 -c - >/dev/null
  unzip -qo "$CACHE/yaci.zip" -d "$CACHE"
fi
# DevKit would download the node itself, but it neither tries again nor checks what it got.
if [ ! -x "$CACHE/home/cardano-node/bin/cardano-node" ]; then
  curl -fsSL --retry 5 --retry-all-errors --speed-limit 10000 --speed-time 30 -o "$CACHE/node.tar.gz" \
    "https://github.com/IntersectMBO/cardano-node/releases/download/$NODE_VERSION/cardano-node-$NODE_VERSION-$NODE.tar.gz"
  echo "$NODE_SHA256  $CACHE/node.tar.gz" | shasum -a 256 -c - >/dev/null
  mkdir -p "$CACHE/home/cardano-node"
  tar xzf "$CACHE/node.tar.gz" -C "$CACHE/home/cardano-node"
  rm "$CACHE/node.tar.gz"
fi

work=$(mktemp -d)
network=
finish() {
  if [ -n "$network" ]; then
    kill -TERM "$network" 2>/dev/null || true
    wait "$network" 2>/dev/null || true
    # The node and its companions run on their own; their programs are all below this folder. A node that is busy
    # can miss a signal, so ask until it is gone.
    for _ in $(seq 20); do
      pkill -TERM -f "^$CACHE/home/" || break
      sleep 1
    done
    pkill -KILL -f "^$CACHE/home/" || true
  fi
  rm -rf "$work"
}
trap finish EXIT

[ -d ../node_modules ] || (cd .. && npm ci --ignore-scripts)
[ -d ../../protocol/node_modules ] || (cd ../../protocol && npm ci --ignore-scripts)

# The scripts with one change: proposals wait 5 seconds instead of two days.
mkdir "$work/project"
cp -R ../aiken.toml ../aiken.lock ../lib ../validators "$work/project/"
sed -i.bak 's/config_delay = 172_800_000/config_delay = 5_000/' "$work/project/lib/xfn/token/tx.ak"
! cmp -s "$work/project/lib/xfn/token/tx.ak" "$work/project/lib/xfn/token/tx.ak.bak" || { echo "The delay was not found" >&2; exit 1; }
rm "$work/project/lib/xfn/token/tx.ak.bak"
(cd "$work/project" && "$AIKEN" build >"$work/build.log" 2>&1) || { cat "$work/build.log" >&2; exit 1; }

# Every run starts a new ledger; only the programs are kept.
rm -rf "$CACHE/home/local-clusters"
(cd "$CACHE/yaci-cli-$VERSION" && exec ./yaci-cli "-Dyaci.cli.home=$CACHE/home" up --enable-kupomios true --tail true) \
  >"$work/network.log" 2>&1 </dev/null &
network=$!
ready() {
  curl -s http://127.0.0.1:1337/health | grep -Eq '"networkSynchronization": ?1(\.0+)?[,}]' && curl -sf http://127.0.0.1:1442/health >/dev/null
}
for _ in $(seq 300); do
  ready && break
  kill -0 "$network" 2>/dev/null || break
  sleep 1
done
ready || { grep -v Extracting "$work/network.log" | tail -n 60 >&2; echo "The network did not start" >&2; exit 1; }

export OGMIOS_URL=http://127.0.0.1:1337 KUPO_URL=http://127.0.0.1:1442
export GENESIS_URL=http://127.0.0.1:10000/local-cluster/api/admin/devnet/genesis/shelley
export FAUCET_URL=http://127.0.0.1:10000/local-cluster/api/addresses/topup
WORK="$work" XFN_TEST_BLUEPRINT="$work/project/plutus.json" XFN_TEST_DELAY=5000 node live.mjs
