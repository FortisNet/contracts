#!/usr/bin/env bash
# Start one XRP Ledger server in Docker with a ledger of its own, run live.mjs against it, and remove it.
# Needs Docker and Node.js 22+. Listens on 127.0.0.1:6006 only.
set -euo pipefail
cd "$(dirname "$0")"

IMAGE=xrplf/xrpld:3.5.0@sha256:1696562b83c70c8e3663bdf34fec936ecab756f0b26e6a28f9cfa2b15ab20ada
NAME=xfn-xrpl-test

if docker inspect "$NAME" >/dev/null 2>&1; then
  echo "A container named $NAME already exists. Remove it first: docker rm -f $NAME" >&2
  exit 1
fi
work=$(mktemp -d)
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

[ -d ../node_modules ] || (cd .. && npm ci --ignore-scripts)
[ -d ../../protocol/node_modules ] || (cd ../../protocol && npm ci --ignore-scripts)

# The amendments that are active on the main network and matter here. Nothing newer is switched on, so a test
# cannot pass because of a feature the main network does not have.
cat > "$work/xrpld.cfg" <<'CFG'
[server]
port_ws
[port_ws]
port = 6006
ip = 0.0.0.0
admin = 0.0.0.0
protocol = ws
[node_db]
type = NuDB
path = /tmp/db
[database_path]
/tmp/db
[features]
MPTokensV1
TokenEscrow
fixTokenEscrowV1
TicketBatch
ExpandedSignerList
MultiSignReserve
Credentials
DepositAuth
DeletableAccounts
fix1543
fix1571
fix1623
Escrow
CFG
chmod 755 "$work"; chmod 644 "$work/xrpld.cfg"
docker run -d --name "$NAME" --platform linux/amd64 -p 127.0.0.1:6006:6006 -v "$work/xrpld.cfg:/etc/xrpld/xrpld.cfg:ro" \
  "$IMAGE" --standalone --start --conf /etc/xrpld/xrpld.cfg >/dev/null
WORK="$work" node live.mjs || { status=$?; docker logs --tail 20 "$NAME" >&2; exit "$status"; }
