#!/usr/bin/env bash
# For a checkout without the programs' real key pairs, such as in CI: makes new ones, puts their addresses into the
# source and builds. run.sh can then deploy to a local validator. This CHANGES THE SOURCE: use a checkout that you can
# throw away, and never deploy to a public network from it. Stops if there are key pairs already.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -e deploy/keys ]; then echo "deploy/keys exists already. Nothing was changed." >&2; exit 1; fi
(umask 077 && mkdir deploy/keys)
for program in controller bridge; do
  old=$(sed -n 's/^declare_id!("\(.*\)");$/\1/p' "$program/src/lib.rs")
  [ -n "$old" ] || { echo "No address in $program/src/lib.rs" >&2; exit 1; }
  solana-keygen new --no-bip39-passphrase --silent -o "deploy/keys/$program.json"
  new=$(solana-keygen pubkey "deploy/keys/$program.json")
  for file in "$program/src/lib.rs" src/xfn.mjs; do
    grep -q "$old" "$file" || { echo "$file does not have the address of the $program" >&2; exit 1; }
    sed -i.old "s/$old/$new/" "$file" && rm "$file.old"
  done
done
./build.sh
