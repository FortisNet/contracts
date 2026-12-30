# FortisNet Token on Algorand

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on Algorand is an Algorand Standard Asset, so every Algorand wallet and exchange can support it. Two applications,
written in [Algorand Python](https://algorandfoundation.github.io/puya/), decide about new XFN:

```text
xfn/controller.py   The only one that can release XFN: genesis supply, governance, and what a bridge may mint and burn
xfn/bridge.py       Moves XFN between Algorand and one other chain
xfn/protocol.py     The bridge protocol: hashes, certificates and parties
artifacts/          The compiled applications. Deployment uses exactly these files
src/xfn.mjs         The client: calls and receipts for wallets, relayers and validators
deploy/             Deployment script
integration/        The whole system on a real node in Docker
```

The controller creates the asset with all 2,000,000,000 XFN in its own account. Those do not count as supply. Minting sends
XFN out and burning takes it back, so the network itself enforces the limit.

## The token

| Property | Value |
| --- | --- |
| Unit name, decimals | `XFN`, 6 |
| Supply | At most 2,000,000,000 XFN, enforced by the network |
| Circulating supply | From the controller, as in [ARC-62](https://dev.algorand.co/arc-standards/arc-0062/). The asset's `total` is always the maximum |
| Can be frozen, taken back or changed | No. The asset has no manager, reserve, freeze or clawback address |
| Upgradeable | No. The applications have no code for an update or deletion |
| Bridge fee | 0 by default, at most 2%, taken from bridge mints |

## Differences from the EVM token

The governance rules are the same: one genesis mint, two-day proposals with a seven-day window, a limit for each mint, a
chain registry, a pause, and one mint for each source burn. These parts differ because Algorand works differently:

| EVM token | On Algorand |
| --- | --- |
| Transfer fee | **Not possible** without a clawback address, which could also take anyone's XFN |
| Genesis minted in the constructor | `mint_genesis`, once, after the administrator has opted in |
| `permit`, approvals | Not needed: a group of transactions succeeds or fails as one |
| Any number of signatures | At most 16 validators in a group, and both quorums together at most 24 |
| Any recipient | Accounts that have opted in to XFN |
| Records cost gas | They lock up a little ALGO, paid by whoever opens the transfer. Records are kept for good |

**Opting in.** `register` refuses a transfer whose recipient has not. If the recipient opts out before the mint, the mint
fails and can be repeated once they opt in again.

**A replaced bridge.** The controller lets one bridge mint and burn, as the EVM token does. A bridge that is replaced can
do neither from that moment. What was on its way to it is minted by the new bridge, which is created knowing the one it
replaces. See [Replacing the bridge](#replacing-the-bridge).

**Exchanges.** The protocol has no place for a note. Do not send to an exchange that needs one; send to your own account first.

## Build and test

Needs Python 3.12+ and Node.js 22+. The live test also needs Docker.

```sh
python3 -m venv .venv && . .venv/bin/activate && pip install -r requirements.txt
puyapy xfn -Werror --out-dir ../artifacts --no-output-source-map --no-output-teal
npm ci --ignore-scripts && (cd ../protocol && npm ci --ignore-scripts)
npm test
./integration/run.sh
```

The rules of both applications are tested on the node, by `integration/live.mjs`. The two-day delay is not shortened for it:
the test moves the node's clock.

## Deploy

`DEPLOYER_MNEMONIC` has the 25 words of an account that only pays. It keeps no power.

```sh
node deploy/deploy.mjs token testnet --admin ADDRESS
node deploy/deploy.mjs bridge testnet --admin ADDRESS --remote-chain 11155111 \
  --validators-a 0x...,0x...,0x... --quorum-a 2 --validators-b 0x...,0x...,0x... --quorum-b 2
```

Each shows its plan; add `--broadcast` to send. A run that was interrupted is finished by running it again. `ALGOD_SERVER` and
`ALGOD_TOKEN` choose another node. The administrator should be a multisig. The network cannot show whether an address is
one, so mainnet needs `--admin-is-multisig`.

The genesis supply (`--genesis`, default 10,000,000) goes to the administrator. After the first run the administrator opts in to
the asset; running `token` again then mints it.

Then the administrator:

1. Appoints a pauser with `set_pauser`, and a guardian for the bridge with `set_guardian`.
2. Calls `propose_chain` for the other chain and `propose_bridge_minter` on the controller. On the other chain's token,
   proposes this chain with type 2 and its bridge.
3. Two days later, activates all four and pairs both bridges with `set_counterpart`. Pairing is permanent; check the
   addresses first.

## Replacing the bridge

A bridge is paired for good, here and on the other chain, so a new bridge here comes with a new bridge there.

1. Have the validators stop signing `LOCK_FINALIZED` for the old bridges, so that nothing new sets out through them.
2. In `deploy/deployments.json`, rename the entry `bridge` to `previousBridge`. Then create the new bridge with
   `deploy.mjs bridge`, which shows what it replaces, and pair it as above.
3. Call `propose_bridge_minter` with the new bridge and `activate_bridge_minter` two days later. From that moment the
   old bridge and its validators have no power left: it can neither mint nor burn.
4. A transfer that was burned on the other chain for the old bridge is minted by the new one (`mintInherited` in
   `src/xfn.mjs`), once both groups of the new bridge's validators attest that burn. Its ID is still the old one, and
   the controller mints an ID once, so it cannot be minted twice. Its record in the old bridge stays open, with the
   ALGO it locked.
5. What is locked in the old bridge for the other chain can no longer be burned and is refunded after its deadline.

A new bridge inherits only from the one bridge it replaces, so let everything that was on its way to an earlier one
arrive before replacing a bridge a second time.
