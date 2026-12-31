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
deploy/             Deployment scripts: the deployer's account, the deployment, the check of the published metadata,
                    and `verify.mjs`, which checks the deployed token without a key
metadata/           The asset's ARC-3 file and logo, for token.fortisnet.io. The mainnet file and the logo never change
AGENTS.md           For coding agents: what is permanent on mainnet, with a skill under .agents/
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
| Bridge fee | 0 by default, at most 2%, taken from bridge mints. Raising it takes two days |

## On the main network

XFN is live on Algorand since 31 December 2026, deployed from the release
[`xfn-algorand-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-algorand-v1.0.0).

| | |
| --- | --- |
| Asset | [`3829837260`](https://lora.algokit.io/mainnet/asset/3829837260) |
| Controller | application [`3829835563`](https://lora.algokit.io/mainnet/application/3829835563), account `HCBXCLZGUQIGC5RHWQOH5O3ZT3MBYLIDMLSP7KCOKKOZL4GXOVDNA6PHDM`, which is also the asset's creator and reserve address |
| Minted at creation | 10,000,000 XFN, to the administrator |
| Administrator and pauser | `EQ4NIOXTB2XQANMETGH27RSZBA3ZZEWAL3RAFCXBGCXYJFVN3YOLRHSDIY` |
| Bridge | none appointed, so nothing more can be minted |
| Metadata | `https://token.fortisnet.io/algorand`, SHA-256 `41c0c78840141aab28fdad0955a2861a54cfb279c535e23695af7258a9054a32`; the file is `metadata/algorand.mainnet.json` |
| Controller's program | SHA-256 `2ce7f46acd760f443cb1fb115326a9b5b9a431336d5b296defd3c72fc6eab22f` |
| Transactions | controller [`IVZ4JXTV…`](https://lora.algokit.io/mainnet/transaction/IVZ4JXTVIN7WA232AD46V5LNFZRFJJFCBW344BA52BYKPKUSBM4Q), asset [`ATXGSW3R…`](https://lora.algokit.io/mainnet/transaction/ATXGSW3R7AC3ZZQZEWVERN7WHRPP7YVVGKH7UH7XF4J65HG6HHUA), genesis mint [`YGIG46UM…`](https://lora.algokit.io/mainnet/transaction/YGIG46UM6XM6OKZMHEVQUKBLN64Y2BQKTFTP3US77FZYF34JPLPQ) |

`deploy/deployments.json` holds the record, and `node deploy/verify.mjs mainnet` checks all of it against the network
without a key.

> **Never change the metadata or the logo.** From now on `https://token.fortisnet.io/algorand` and
> `https://token.fortisnet.io/assets/xfn-token.png` must never change, move or stop being served: the asset holds the
> hash of the first, and the first holds the hash of the second, for good. That means `metadata/algorand.mainnet.json`
> and `metadata/xfn.png` here, and `algorand` and `assets/xfn-token.png` in the `token-page` repository. One changed
> byte makes every wallet's integrity check fail, and nothing on chain can be updated to match. A new logo gets a new
> file name. `node deploy/metadata.mjs --app 3829835563 --live` checks what the website serves.

### Liquidity

XFN trades against ALGO on [Tinyman](https://tinyman.org), the largest exchange on Algorand, since 31 December 2026.

| | |
| --- | --- |
| Pool | [XFN / ALGO on Tinyman](https://app.tinyman.org/pool/ZH44KQUOL2GVMUDHTB6XYUZHURK5RYBYU26WYTKTP3O4FNCC7N3RBRI7PQ), version 2 |
| Pool account | `ZH44KQUOL2GVMUDHTB6XYUZHURK5RYBYU26WYTKTP3O4FNCC7N3RBRI7PQ` |
| Pair | XFN, asset `3829837260`, and ALGO |
| Pool token | asset [`3829866622`](https://lora.algokit.io/mainnet/asset/3829866622), `TinymanPool2.0 XFN-ALGO` |
| Fee | 0.3% of each trade |

The pool belongs to Tinyman's contracts, not to the ones in this folder: the controller has no part in it and cannot
stop, change or drain it. Anyone can trade in it or add to it, at the price the pool has at that moment, and whoever
adds receives pool tokens that withdraw their share. What it holds and its price change with every trade, so they are
not written here; the pool's page or its account on the network show them. XFN in the pool counts as circulating.

Before trading, check the asset ID. A token's name and unit can be copied on Algorand; `3829837260` cannot.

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
| The bridge fee is set at once | Lowered at once with `set_bridge_fee`; raised with `propose_bridge_fee` and two days' notice, which gives transfers on their way time to finish at the old fee |
| The bridge is trusted not to change | The controller notes the version of the bridge's programs when it is proposed, and refuses a bridge whose programs were replaced since. An EVM contract cannot be replaced in that way |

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
run `puyapy integration/probe -Werror --out-dir . --no-output-source-map --no-output-teal`. One line stays untested: the
choice of the main network's chain ID, since the test network is never the main one.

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

**Checking it.** `node deploy/verify.mjs mainnet` compares the token on the network with this repository. It reads
only and needs no key, so anyone can run it, against any node (`ALGOD_SERVER`). It checks the controller's program,
the asset and that nobody can change it, the administrator, the appointed bridge and, on mainnet, the published
metadata; and it shows what circulates and how much ALGO the controller has to spare above what it must hold. Its
facts come from `deploy/deployments.json`, where the deployment also keeps the network's genesis hash, the three
transactions (controller, asset, genesis mint), the hashes of the program and the metadata, and the commit.

The genesis supply (`--genesis`, default 10,000,000) goes to the administrator. If that is the account of `.env`, one run
opts it in and mints. Otherwise the administrator opts in to the asset after the first run, and running `token` again mints.

The asset's reserve address needs no account: it is the controller's own, which has no key.

Then the administrator:

1. Appoints a pauser with `set_pauser`, and a guardian for the bridge with `set_guardian`. For a bridge fee, names
   the treasury with `set_bridge_fee` (fee 0) and calls `propose_bridge_fee`.
2. Calls `propose_chain` for the other chain and `propose_bridge_minter` on the controller. On the other chain's token,
   proposes this chain with type 2 and its bridge.
3. Two days later, activates all four and pairs both bridges with `set_counterpart`. Pairing is permanent; check the
   addresses first.

During those two days anyone can check the proposed bridge against `artifacts/Bridge.arc56.json`. The proposal holds
the version of its programs, which the network counts up when they change: a bridge that changed while it waited is not
appointed, and one that changes afterwards can neither mint nor burn until it is appointed again.

## Running it

**What the administrator can and cannot do.** It cannot mint, take or freeze XFN, nor change the asset or the
applications. It decides which bridge may mint, and everything it grants takes two days: a bridge, a chain, a higher
limit, a higher fee, a new administrator. What only takes away works at once: pausing, removing the bridge, lowering
the limit or the fee. A pauser can pause and withdraw proposals, except a handover, and only the administrator resumes.

**Raising the fee.** The fee is taken when a transfer is minted, not when it set out, and a mint has no deadline. So
the two days of `propose_bridge_fee` are notice, not a promise: a transfer that is still not minted when the raise is
activated pays the new fee, and one whose sender asked for a minimum above what is then left is not minted until the
fee is lowered again. Before `activate_bridge_fee`, have the relayers mint what is registered, and check that nothing
is left waiting.

**Transfers on their way.** A transfer that is burned on the other chain is minted here later, and cannot be refunded
there. Until the cause is undone it is not minted while the bridge is paused, removed or replaced without its
successor, or while the limit for one mint is below its amount. So before pausing for long, removing a bridge or
lowering the limit, have the validators stop signing new transfers first, as in "Replacing the bridge". If the
administrator's key is lost while the bridge is paused, nothing is minted again: keep that key as a multisig.

**The single key at the start.** Until the handover, the key in `deploy/.env` is the whole of the governance. Hand over
to a multisig soon, with `propose_admin` and `activate_admin`. An account on Algorand can also be rekeyed: whoever holds
the administrator's key can hand its signing to another key at once, and the two days of a handover do not apply to that.

**After a handover** the new administrator checks what the old one left: the pauser, if it was someone else, and the
fee and treasury stay as they are. Proposals of the old administrator are void; `cancel` removes what they still hold.

**The genesis supply** goes to the administrator named at creation, also if the administration is handed over before
`mint_genesis` is called. The deployment mints it at once.

**The supply** is the asset's total less what the controller holds; read it from the network or from
`arc62_get_circulating_supply`. Do not add up events: anyone can send XFN to the controller, which takes it out of
circulation for good without one.

**ALGO.** The controller's account pays for the storage of waiting proposals and registered chains, a few hundredths
of an ALGO each, out of the 1 ALGO it is deployed with. If it runs short, proposals are refused until anyone sends it
more. Mints pay for their own records.

**The pauser** can withdraw every proposal but a handover as often as it likes. One that obstructs is replaced at once
with `set_pauser`.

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
