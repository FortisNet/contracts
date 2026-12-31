# FortisNet Token (XFN) on Cardano

> FortisNet Token (XFN) is a multichain digital token designed for the AI agent economy with a 2 billion supply cap. The policy cannot be changed, and nobody can freeze, take or block XFN.

Website: https://fortisnet.io
Contact: support@fortisnet.io
Security: security@fortisnet.io

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on Cardano is a native token. The ledger itself moves it, so sending it costs the same as sending ada and runs no
script. Two scripts, written in [Aiken](https://aiken-lang.org) for Plutus V3, decide only about new XFN:

```text
validators/token/          The token: controller.ak, its minting policy with genesis supply, governance, and what its bridge may mint and burn
validators/bridge/         The bridge: bridge.ak, which moves XFN between Cardano and one other chain
lib/xfn/token/             What the token is made of: its state, its names, the cap, and reading of transactions
lib/xfn/bridge/            What only the bridge needs: the bridge protocol, its state and its test fixtures
registry/                  The logo and the signed entry for the Cardano Token Registry
..._test.ak                Tests next to what they test: whole transactions, each valid one and the same with one thing wrong
plutus.json                The compiled scripts, which deployment uses
src/xfn.mjs                Builds every transaction the scripts accept
deploy/                    Deployment, and the administrator's transactions
integration/               The whole system on a real Cardano node
```

## The token

| Property | Value |
| --- | --- |
| Name, ticker, decimals | `XFN`, `XFN`, 6 |
| Asset name | `0014df10` + `XFN`: a fungible token under [CIP-68](https://cips.cardano.org/cip/CIP-68), with its metadata on the ledger |
| Supply | At most 2,000,000,000 XFN, enforced by the policy |
| Can be frozen, taken back or paused | No. Pausing stops only bridge mints |
| Upgradeable | No. The policy and the metadata can never change |
| Bridge fee | 0 by default, at most 2%, taken from bridge mints |

## On the main network

XFN was created on Cardano's main network on 31 December 2026. Its source is tagged as the release
[`xfn-cardano-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-cardano-v1.0.0), which says how to build the scripts again and arrive at the policy ID.

| | |
| --- | --- |
| Policy ID | [`d608fa3a25e19719c0264becf63dc5ee4e0875b3d991a25b7bcbc464`](https://cardanoscan.io/tokenPolicy/d608fa3a25e19719c0264becf63dc5ee4e0875b3d991a25b7bcbc464) |
| Asset | `d608fa3a25e19719c0264becf63dc5ee4e0875b3d991a25b7bcbc464.0014df1058464e` |
| Fingerprint | [`asset1k0x0nshpyw472sldvctqftm4ut5ara0004l393`](https://cardanoscan.io/token/asset1k0x0nshpyw472sldvctqftm4ut5ara0004l393) |
| Created in | [`c82d245840197bc08e5a0873c436bf53fa77e5c667a89b7d133888ce540f0c92`](https://cardanoscan.io/transaction/c82d245840197bc08e5a0873c436bf53fa77e5c667a89b7d133888ce540f0c92) |
| Script published in | [`9db7038e99a7328581305388e35ace16cf86f7c8a40404216d4232074a26b404`](https://cardanoscan.io/transaction/9db7038e99a7328581305388e35ace16cf86f7c8a40404216d4232074a26b404) |
| Administrator | [`addr1qxc0dv8rx86hvlkvx883a473p7fg7jj8ash659c6pttrke6muh58h5c5ll24u4dqj2ffrgx936j4xn4k33rp9n2gvcjskjgl0p`](https://cardanoscan.io/address/addr1qxc0dv8rx86hvlkvx883a473p7fg7jj8ash659c6pttrke6muh58h5c5ll24u4dqj2ffrgx936j4xn4k33rp9n2gvcjskjgl0p) |
| Genesis supply | 10,000,000 XFN, to the administrator |

The policy ID begins and ends like the token's address on EVM chains, `0xd608f...bc464`; `deploy/vanity.mjs` found the
nonce for that. No bridge is appointed yet, so nothing more can be minted. `deploy/deployments.json` holds the record.
The controller of this token is the code as it was then and can never change.

## Differences from the EVM token

The governance rules are the same: one genesis mint, two-day proposals with a seven-day window, a limit for each mint,
a pause, and one mint for each source burn. These parts differ because Cardano works differently:

| EVM token | On Cardano |
| --- | --- |
| Transfer fee | **Not possible.** No script runs when a native token moves |
| Approvals, `permit` | Not needed: a transaction names everything it spends |
| `totalSupply` | `supply` in the controller's state. XFN that holders burn themselves is not subtracted, so the real supply is never higher |
| Chain registry | None. The bridge is paired with one chain, after a two-day proposal |
| Every transfer ID is stored | One 32-byte root of a [Merkle tree](https://github.com/aiken-lang/merkle-patricia-forestry) of them. A mint carries proofs that it is new |
| Role addresses | Key hashes or script hashes, such as a native multisig |
| Any recipient | Base and enterprise addresses. A Plutus V1 script could never spend what it receives, so do not send there |

## How it works

**The controller** keeps its state in one output, marked by a token that exists once. Minting for the bridge has to
spend that output, so mints and bridge burns happen one after another. Anyone can burn XFN they hold without it.

**The bridge** has its own state in another output, which transfers only read. Each transfer is an output of its own,
marked by a token named after the transfer ID, so locks, registrations and refunds do not wait for one another.

**Closing.** The administrator or the bridge's guardian can close the bridge to new transfers at once; only the
administrator can reopen it. Transfers under way are not affected: they are burned, minted, refunded or cancelled as
usual.

**Together.** A burn or a mint runs both scripts in one transaction, and each checks that the other was given exactly the
same action. The administrator can replace the bridge with another one after a two-day proposal. Then the old bridge can
no longer mint or burn, but it still refunds what is locked in it, and the new bridge mints what was burned on the other
chain for the old one. See [Replacing the bridge](#replacing-the-bridge).

**What stays.** Three outputs at the controller's address can never be spent away: the state, which every change makes
anew in the same place; the metadata; and any output that carries a published script, which transactions refer to. A
mint for the bridge does not fit in a transaction that carries both scripts, so they are published once and stay.
`deploy.mjs publish` looks whether they are still where the records say and publishes again what is not.

**Proposals.** A sensitive change waits two days and can then be carried out for seven. The administrator and the
pauser can cancel it. Once its seven days are over, anyone can clear it away (`change ... '{"cancel":"minter"}'
--expired`). Clearing the minter also drops a bridge that waits to be appointed, so that nobody can undo the stop.

**Announcing.** The administrator can make a transaction that changes nothing (`change ... '{"announce":"..."}'`). It
shows that whoever controls the token made it, so what it carries in its metadata is the administrator's word: a
message, or a registration of the token. The controller cannot see metadata and checks none of it.

**Changes that change nothing** are refused: pausing what is paused, setting the pauser or the fee that is already set.
Each would only take the state from whoever was about to use it. The pauser can be neither the controller itself nor
the bridge, because both take part in transactions that anyone can make.

**Time.** A script sees only the window in which its transaction is valid. "Before" has to hold at the end of that window,
"after" at its start.

**Ada.** Every output holds some ada. A deposit's ada goes back to the sender. The ada of a registration goes to the
recipient with the XFN, or back to whoever registered if the transfer is cancelled.

**Marks.** Each payment by the bridge carries the transfer ID as its datum, so that one payment cannot count twice.
Wallets spend such outputs as usual.

**Validators** use the same secp256k1 keys as on EVM chains, listed here as compressed public keys, at most 16 in each group.

## Build and test

Needs [Aiken 1.1.24](https://github.com/aiken-lang/aiken/releases/tag/v1.1.24). Another version compiles other scripts, with
other hashes. The JavaScript needs Node.js 22+.

```sh
aiken check                              # the scripts
npm ci --ignore-scripts && npm test      # the library and the deployment script
./integration/run.sh                     # everything on a real node; about 4 minutes, longer the first time
```

The live test uses scripts whose proposals wait 5 seconds instead of two days, and nothing else changed.
`npm run fixtures` writes the signatures the Aiken tests need again.

## Deploy

`node deploy/wallet.mjs` makes the wallet that deploys: it writes 24 new seed words and the private key they give
into `deploy/.env`, which is not part of the repository, and shows the wallet's address. A wallet such as Eternl
restores it from the words. If there is a `deploy/.env` already, nothing is written; `--show` shows its address. Send ada there: about 100 for the token and 100 for the
bridge, most of which stays with the scripts. Each plan says how much is needed and how much the wallet holds, and
nothing is sent from a wallet that holds too little. Unless `--admin` names another address, this wallet is also the
administrator and gets the genesis supply. Keep a copy of `deploy/.env` somewhere safe, and hand the administration of a
token on the main network over to a multisig.

A deployer with a key of its own, in a file outside the repository, is named with `--key-file`, and its
administrator with `--admin`:

```sh
export BLOCKFROST_PROJECT_ID=...         # or OGMIOS_URL and KUPO_URL of your own node
node deploy/wallet.mjs                   # once: makes deploy/.env and shows the address to send ada to
node deploy/deploy.mjs token testnet     # the wallet of deploy/.env deploys and administers
node deploy/deploy.mjs token testnet --admin addr_test1... --key-file ~/deployer.sk
node deploy/deploy.mjs bridge testnet --admin addr_test1... --key-file ~/deployer.sk --remote-chain 11155111 \
  --validators-a 02...,03...,02... --quorum-a 2 --validators-b 02...,03...,02... --quorum-b 2
```

**An ID of a wanted form.** The policy's ID follows from the controller's code, the output its creation spends and a
nonce that the script ignores. `node deploy/vanity.mjs --seed <transaction>#<index> --prefix d608f --suffix bc464`
looks for the nonce that gives an ID beginning and ending so, and `--estimate` says how long that takes on the
machine: every digit wanted is 16 times the work. The trying is done by `deploy/vanity.c`, which the script compiles
itself and which needs a C compiler. Deploy with the `--seed` and `--nonce` it prints. Whatever is found
holds only for the code as it is then.

Each shows its plan; add `--broadcast` to send. The token's plan lists its metadata, which is in `METADATA` in `src/xfn.mjs` and
can never be corrected afterwards: read it before you send. The script reads it back from the ledger and checks it. A run that was interrupted is finished by running it again. The
genesis supply (`--genesis`, default 10,000,000) goes to the administrator, which should be a multisig.

The administrator then acts through `change`, which prints a transaction for its wallet to sign. In order:

1. `change testnet controller '{"propose":{"kind":"minter","value":"<bridge hash>"}}' --from addr_test1...`
2. `change testnet bridge '{"propose":{"kind":"counterpart","value":{"bridge":"0x...","token":"0x...","chainType":1}}}' --from ...`
3. On the other chain's token, propose this chain with type 2 and its bridge as minter.
4. Two days later, activate all of them, and call `setCounterpart` there with the values `bridge` printed.

Pairing is permanent. Check the other chain's addresses before step 2, because nothing here can.

## Replacing the bridge

A bridge is paired for good, here and on the other chain, so a new bridge here comes with a new bridge there. The
token's rules are the same as on EVM chains: one bridge can mint, and a bridge that is replaced can no longer mint or
burn from that moment. What was on its way to it is finished by the new bridge, which is made to know the one it
replaces.

1. Close the old bridge: `change ... bridge '{"closed":true}'`, by the administrator or the guardian. From then on
   nothing new is locked in it or registered at it. Close the bridge on the other chain as well, if it can be.
2. In `deploy/deployments.json`, rename the entry `bridge` to `previousBridge`. Then create the new bridge with
   `deploy.mjs bridge`, which shows what it replaces, and pair it as above.
3. Propose the new bridge as minter and activate it two days later.
4. A transfer that was burned on the other chain for the old bridge is minted by the new one (`mintInherited` in
   `src/xfn.mjs`), once both groups of the new bridge's validators attest that burn. Its ID is still the old one, so
   it cannot be minted twice. The ada of its registration stays in the old bridge.
5. What is locked in the old bridge for the other chain can no longer be burned and is refunded after its deadline.

A new bridge inherits only from the one bridge it replaces, so let everything that was on its way to an earlier one
arrive before replacing a bridge a second time. The old bridge and its validators have no power left after step 3.

## Standards

| Standard | Here |
| --- | --- |
| [CIP-14](https://cips.cardano.org/cip/CIP-14), fingerprint | Derived from the policy and the name. The deployment prints it |
| [CIP-20](https://cips.cardano.org/cip/CIP-20), messages | Every transaction of the administrator says in words what it does. Nothing checks the words |
| [CIP-26](https://cips.cardano.org/cip/CIP-26), token registry | Not on the ledger: an entry to submit once XFN exists on the main network, see below |
| [CIP-31](https://cips.cardano.org/cip/CIP-31), [CIP-32](https://cips.cardano.org/cip/CIP-32), [CIP-33](https://cips.cardano.org/cip/CIP-33) | The state is read by reference, datums are inline, and the scripts are published once |
| [CIP-57](https://cips.cardano.org/cip/CIP-57), blueprint | `plutus.json`, which the build writes and the tests compare with the source |
| [CIP-67](https://cips.cardano.org/cip/CIP-67), [CIP-68](https://cips.cardano.org/cip/CIP-68) | XFN has the label 333, its metadata the label 100, in version 1 of the datum, which the controller demands |
| [CIP-88](https://cips.cardano.org/cip/CIP-88), policy registration | Not possible yet: version 1 knows only native scripts, and XFN's policy is a Plutus script. An announcement by the administrator can carry a registration once the standard takes one from such a policy |

**The token registry.** Many wallets and explorers take a token's name, decimals and logo from the
[Cardano Token Registry](https://github.com/cardano-foundation/cardano-token-registry) and not from the ledger.
`node deploy/deploy.mjs registry mainnet` prints the subject, the fingerprint and the commands that make the entry
from the same values as the metadata, with the logo in `registry/xfn.png`. The signed entry is kept in `registry/`. Its
signing key is `deploy/registry-owner.skey`, which git ignores: a later change to the entry has to be signed with it. The registry asks for no source code. A
native token's entry carries its policy script; XFN's policy is a Plutus script, so its entry carries none and is
signed with a key of your own. Keep that key: a later change of the entry is signed with it again.

## For relayers

A mint needs the current tree of all earlier mints. `Minted` in `src/xfn.mjs` keeps it. If it is lost, nothing is lost
with it: `rebuildMinted(lucid, controller, kupoUrl)` makes it again from the transactions that spent the controller's
state, and checks the result against the ledger. Each mint names its transfer and its burn in its redeemer, but Kupo
does not report redeemers reliably, so every mint this library builds also carries the two as a note in its metadata,
under the label 5785166, and the note is what is read. Build mints with this library, or add the same note.

Every mint and every burn for the bridge spends the controller's one state, so they happen one after another: about
one in each block. A relayer whose transaction loses to another builds it again on the new state.

`supply` in the state counts what was minted less what the bridge burned. XFN that holders burn themselves is not
taken off, so an indexer that wants the supply in circulation subtracts those burns, which carry the redeemer
`HolderBurn`.
