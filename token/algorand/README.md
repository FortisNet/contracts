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
deploy/             Deployment scripts: the deployer's account, the deployment, and the check of the published metadata
metadata/           The asset's ARC-3 file and logo, for token.fortisnet.io
integration/        The whole system on a real node in Docker
```

The controller creates the asset with all 2,000,000,000 XFN in its own account. Those do not count as supply. Minting sends
XFN out and burning takes it back, so the network itself enforces the limit.

## The token

| Property | Value |
| --- | --- |
| Unit name, decimals | `XFN`, 6 |
| Supply | At most 2,000,000,000 XFN, enforced by the network |
| Circulating supply | The asset's `total` less what its reserve address holds. That address is the controller's account, where everything not minted is. The controller also answers as [ARC-62](https://dev.algorand.co/arc-standards/arc-0062/) asks, and the asset names it: in its metadata and in a note on the transaction that created it |
| Name, description and logo | [ARC-3](https://dev.algorand.co/arc-standards/arc-0003/): the asset links to `https://token.fortisnet.io/algorand#arc3` and holds the hash of that file, which the controller works out for itself |
| Can be frozen, taken back or changed | No. The asset has no manager, freeze or clawback address. The reserve address has no power |
| Upgradeable | No. The applications have no code for an update or deletion |
| Bridge fee | 0 by default, at most 2%, taken from bridge mints |

## Differences from the EVM token

The governance rules follow the EVM token: one genesis mint, two-day proposals with a seven-day window, a limit for each
mint, a chain registry, a pause, and one mint for each source burn. These parts differ because Algorand works differently:

| EVM token | On Algorand |
| --- | --- |
| Transfer fee | **Not possible** without a clawback address, which could also take anyone's XFN |
| Genesis minted in the constructor | `mint_genesis`, once, after the administrator has opted in |
| `permit`, approvals | Not needed: a group of transactions succeeds or fails as one |
| Any number of signatures | At most 16 validators in a group, and both quorums together at most 24 |
| Any recipient | Accounts that have opted in to XFN |
| Records cost gas | They lock up a little ALGO, paid by whoever opens the transfer. Records are kept for good |

And these differ because the controller is kept simpler. None of them changes who can mint:

| EVM token | On Algorand |
| --- | --- |
| A new administrator accepts at any time after the two days | Within seven days after them, like every other proposal. Later, propose again |
| The old administrator's pause role is taken away, and the new one grants it afresh | A pauser who was the old administrator is replaced by the new one. The administrator can always pause |
| Any number of pausers, by role | One pauser, set with `set_pauser`, besides the administrator |
| Accounts with the fee-exempt role pay no bridge fee: at first the administrator, the treasury and the bridge | Only the treasury pays none. Nobody else can be exempted |
| XFN and other tokens sent to the token contract by mistake can be recovered | No recovery. XFN sent to the controller counts as not minted again; other assets cannot be sent to it at all |
| A chain that is proposed cannot be proposed again until that is cancelled | Proposing it again replaces the proposal and starts the two days afresh |
| A chain needs a known type, and must not be this chain | Also: IDs below 2^32 are EVM chains, and all others are not |
| The limit for one mint can be set again to what it is | Lowering needs a lower limit |
| The index of a source burn is 32 bits wide | 64 bits. Certificates carry it as 32 bytes on every chain, so they agree |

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

Some checks of the controller can only be reached by the appointed bridge, which never sends what they refuse. For
those the test appoints `integration/probe/probe.py` as the bridge of a second controller: an application that calls the
controller with whatever it is told to. Its compiled form is committed beside it; after changing it or the controller,
run `puyapy integration/probe -Werror --out-dir . --no-output-source-map --no-output-teal`. Two lines stay untested: the
choice of the main network's chain ID, since the test network is never the main one, and the check in
`activate_bridge_minter` that the bridge is not the administrator, which no order of calls can reach because
`propose_bridge_minter` and `propose_admin` already refuse it and a handover withdraws every waiting proposal.

## Deploy

`node deploy/wallet.mjs` makes the account that pays and writes it to `deploy/.env`, which only you can read and which
is not part of the repository: its 25 words, which a wallet such as Pera imports, and its private key. It shows the
address; send it 3 ALGO for the token and 3 for the bridge. It never overwrites a `.env` that is there.

```sh
node deploy/wallet.mjs
node deploy/deploy.mjs token testnet
node deploy/deploy.mjs bridge testnet --remote-chain 11155111 \
  --validators-a 0x...,0x...,0x... --quorum-a 2 --validators-b 0x...,0x...,0x... --quorum-b 2
```

Each shows its plan, with the account that pays and the administrator; add `--broadcast` to send. A run that was
interrupted is finished by running it again. `ALGOD_SERVER` and `ALGOD_TOKEN` choose another node.

**Who pays and who administers.** The account of `.env` pays, or the one whose 25 words are in `DEPLOYER_MNEMONIC` if
that is set. Without `--admin`, the account that pays is also the administrator and receives the genesis supply.
`--admin ADDRESS` names another, and then the account that pays keeps no power. The administrator can be a single key or
a multisig; the contracts and this script treat both alike. One that starts as a single key hands over to a multisig with
`propose_admin`, and the multisig accepts with `activate_admin`: at the earliest two days later and at the latest nine.

**Metadata.** The asset holds a link to its metadata and that file's hash, and neither can change once the asset exists.
The file names the controller's application ID, as ARC-62 asks, so it can only be written once the controller exists.
`metadata/algorand.json` is that file with 0 for the ID, and the controller works out the hash of the file with its own
ID. So a mainnet deployment has a step in the middle:

1. The first run checks that token.fortisnet.io serves the logo and a metadata file to any website, creates the
   controller, writes `metadata/algorand.mainnet.json` for it, and stops.
2. Publish that file at `https://token.fortisnet.io/algorand`, and commit it. It must never change again, nor the logo.
3. The second run checks that the website serves exactly that file, and creates the asset.

```sh
node deploy/metadata.mjs                   # the files here match each other and the controller
node deploy/metadata.mjs --live            # and token.fortisnet.io serves the logo and a file, to any website
node deploy/metadata.mjs --app ID --live   # and that file is exactly the one for the controller with this ID
```

Other networks have no such step: their assets hold the same link, and the hash of a file that is not published.

The genesis supply (`--genesis`, default 10,000,000) goes to the administrator. If that is the account of `.env`, one run
opts it in and mints. Otherwise the administrator opts in to the asset after the first run, and running `token` again mints.

The asset's reserve address needs no account: it is the controller's own, which has no key.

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
