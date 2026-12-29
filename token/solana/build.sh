#!/usr/bin/env bash
# Builds both programs to target/deploy. Needs the Solana CLI 4.4.2 on the PATH.
# Each is built on its own: together, Cargo would give the controller the bridge's settings and leave out its entry point.
set -euo pipefail
cd "$(dirname "$0")"

# The compiler is fixed, because another one gives a program with other bytes, which cannot be compared.
TOOLS=v1.57
for program in bridge controller; do
  cargo build-sbf --tools-version "$TOOLS" --manifest-path "$program/Cargo.toml" --sbf-out-dir target/deploy -- --locked
done
for program in bridge controller; do
  [ "$(wc -c <"target/deploy/xfn_$program.so")" -gt 50000 ] || { echo "The $program was built without its code" >&2; exit 1; }
done
