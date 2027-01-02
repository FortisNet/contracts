# FortisNet Token on Stellar

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on Stellar is a classic Stellar asset, so every Stellar wallet, exchange and the network's own market support it.
Two Soroban contracts, written in Rust, decide about new XFN:

```text
build.sh        Builds both contracts exactly as they are deployed
controller/     The only one that can create XFN: genesis supply, governance, and what a bridge may mint and burn
bridge/         Moves XFN between Stellar and one other chain
protocol/       The bridge protocol: hashes, certificates and parties
testkit/        Signing for the tests
deploy/         Deployment scripts: the deployment's accounts, the deployment, the asset's info file,
                `verify.mjs`, which checks the token without a key, `vanity.c`, which finds an issuer whose
                asset contract has a chosen beginning and end, and the two scripts that open the liquidity pool
                and add to it
metadata/       The asset's info file (`stellar.toml`), once the issuer is chosen
integration/    The whole system on a real Stellar network in Docker
```

The asset's issuer first hands control of the
[asset's contract](https://developers.stellar.org/docs/tokens/stellar-asset-contract) to the controller, and is then
locked for good. After that the controller's code is the only way to create XFN.

| To | Read |
| --- | --- |
| find the live token, its addresses and its links | [On the main network](#on-the-main-network) |
| know what the token is and who can change it | [The token](#the-token), [Who can do what](#who-can-do-what) |
| see how wallets get its name and logo | [Metadata](#metadata) |
| deploy it and check it | [Deploy](#deploy), [Checking it](#checking-it) |
| tie the deployed code to this source | [Verified build](#verified-build) |
| understand or connect the bridge | [What Stellar refuses before the burn](#what-stellar-refuses-before-the-burn), [Connecting to the hub](#connecting-to-the-hub), [Replacing the bridge](#replacing-the-bridge) |
| know what it costs to keep | [Storage and rent](#storage-and-rent) |
| judge how far it is tested | [Build and test](#build-and-test), [Known limits](#known-limits) |

## On the main network

XFN is live on Stellar since 2 January 2027, deployed from the release
[`xfn-stellar-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-stellar-v1.0.0), which is commit
[`dcd28bc`](https://github.com/FortisNet/contracts/commit/dcd28bc9cbc21f3dfe2ef8000fccd22d17365be5) of `main`.

### The asset

| | |
| --- | --- |
| Asset, as wallets and exchanges know it | `XFN:GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2` |
| To add it in a wallet | code `XFN`, issuer `GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2`, or home domain `token.fortisnet.io` |
| Asset contract, as smart contracts know it | `CD6IPYMF6B6Z37POCRXCCMEGRU7NLBR4Q2EAZJVRTCH4QZ6OG7RBC464` |
| Explorer | [the asset](https://stellar.expert/explorer/public/asset/XFN-GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2) and [its contract](https://stellar.expert/explorer/public/contract/CD6IPYMF6B6Z37POCRXCCMEGRU7NLBR4Q2EAZJVRTCH4QZ6OG7RBC464) on StellarExpert |
| Decimals | 7 on Stellar; the controller and the bridge count in 6 |
| Cap | 2,000,000,000 XFN, enforced by the controller |
| In existence | 10,000,000 XFN, the genesis supply, minted to the administrator |
| Can be frozen or taken back | No: the issuer's flags are off and it is locked |
| Name, description and logo | <https://token.fortisnet.io/.well-known/stellar.toml>, which must stay at that address for good |

The asset contract's address begins `CD6` and ends `BC464`, after the `0xd608f...bc464` of XFN on EVM networks. A
Stellar address has no `0` or `8`, so it cannot match exactly. The address follows from the issuer alone, and
[`deploy/vanity.c`](deploy/vanity.c) found an issuer that gives it; see
[Choosing the asset contract's address](#choosing-the-asset-contracts-address).

### The controller

| | |
| --- | --- |
| Contract | [`CA7JRRTHJSWM2RDAEV5TTHLCC4NXVUOUUQQDU2BATMJVXLHOEPSDGBIX`](https://stellar.expert/explorer/public/contract/CA7JRRTHJSWM2RDAEV5TTHLCC4NXVUOUUQQDU2BATMJVXLHOEPSDGBIX) |
| Code | SHA-256 `ed999b55deaa94d5dc1e2562562ef2e379b884a105c2b9c3816235a7acb3b399`; not upgradeable, and no key owns it |
| Verified build | GitHub attests that its release workflow built this code from `xfn-stellar-v1.0.0`; see [Verified build](#verified-build) |
| Administrator and pauser | `GD5VGEX4KIJ3DFVZZT3RPBP3KKOGGMOHK7BK6EOYWQ3FSXJUKDR3WHZ4`, one key |
| Bridge | none appointed, so nothing more can be minted |
| Bridge mints | not paused, at most 1,000,000 XFN in one mint |
| Bridge fee | 0%, no treasury |

### The accounts

| Account | Address | State |
| --- | --- | --- |
| Issuer | [`GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2`](https://stellar.expert/explorer/public/account/GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2) | Locked on 2 January 2027: nobody can sign for it. Home domain `token.fortisnet.io`. It keeps the 3 XLM it holds, less fees |
| Deployer and administrator | [`GD5VGEX4KIJ3DFVZZT3RPBP3KKOGGMOHK7BK6EOYWQ3FSXJUKDR3WHZ4`](https://stellar.expert/explorer/public/account/GD5VGEX4KIJ3DFVZZT3RPBP3KKOGGMOHK7BK6EOYWQ3FSXJUKDR3WHZ4) | One key, in `deploy/.env` and as the Stellar CLI identity `xfn-deployer`. Holds the genesis supply |

Until the administration is handed to a multisig, that one key can appoint a bridge after two days, which could then
mint up to the cap, and it holds all 10,000,000 XFN. Appoint an emergency pauser with `set_pauser`, and hand the
administration over with `Proposal::Admin`, which the new administrator accepts in person.

### Transactions

| Step | Transaction | By | Cost |
| --- | --- | --- | --- |
| Home domain set on the issuer | [`f55fddbd…`](https://stellar.expert/explorer/public/tx/f55fddbd26e389477bb1a4ebd72bb49d69f4c4899830ea0665d4e472c3977083) | issuer | 0.00001 XLM |
| Asset contract deployed | [`9198b2de…`](https://stellar.expert/explorer/public/tx/9198b2de0391df94d2b9f6114b993d26c4005fb7835d871d84b76f9453b50eee) | deployer | 0.08 XLM |
| Controller's code stored | [`36bb3e18…`](https://stellar.expert/explorer/public/tx/36bb3e1805aa974ed9e830212d5458581fe7e1c757e1742e908476c7e002673e) | deployer | 30.49 XLM |
| Controller deployed | [`e3542531…`](https://stellar.expert/explorer/public/tx/e35425311a2fdce3eff4d4f3b8ea82d14e38ae0951fbc5ed54de93560982ed71) | deployer | 0.11 XLM |
| Asset handed to the controller | [`009ec514…`](https://stellar.expert/explorer/public/tx/009ec5147f4c8342993cd212e878ea439bf4e5caeb1babc74652f845a063e634) | issuer | 0.0004 XLM |
| Issuer locked | [`b5e49774…`](https://stellar.expert/explorer/public/tx/b5e497745d6d29a81492c41e43bef29963813f65b082dfaf22f01fae83643e76) | issuer | 0.00001 XLM |
| Administrator's trustline to XFN | [`00be83e4…`](https://stellar.expert/explorer/public/tx/00be83e41dfe7f711f15c593c25816bf0f205d090af23ebdf1bc2da1ffa69a34) | deployer | 0.00001 XLM |
| Genesis supply minted, ledger 66319780 | [`cc609e4e…`](https://stellar.expert/explorer/public/tx/cc609e4e86195829a7ea6bd78a298978d2a1f7fc8f6ccfb9bbdfa0e956f887d1) | deployer | 0.0007 XLM |

[`deploy/deployments.json`](deploy/deployments.json) holds the record, and `node deploy/verify.mjs mainnet` checks
all of it against the network; it needs no key. See [Checking it](#checking-it).

### The liquidity pool

XFN trades against XLM in the Stellar network's own liquidity pool since 2 January 2027.

| | |
| --- | --- |
| Pool | [`LCFUF2JFAGGGBA25ULKARAWXAFWWBU7MAQV4QIGNBEEKBLAXZUU4XLWD`](https://stellar.expert/explorer/public/liquidity-pool/8b42e925018c60835da2d40882d7016d60d3ec042bc820cd0908a0ac17cd29cb) |
| Pool ID | `8b42e925018c60835da2d40882d7016d60d3ec042bc820cd0908a0ac17cd29cb` |
| Pair | XLM and `XFN:GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2` |
| Fee | 0.3% of each trade, which goes to those who hold the pool's shares |
| Created | 2 January 2027 at 12:54:11 UTC, in ledger 66320581, when the first trustline to its shares was opened |
| Created by | the deployer, public address [`GD5VGEX4KIJ3DFVZZT3RPBP3KKOGGMOHK7BK6EOYWQ3FSXJUKDR3WHZ4`](https://stellar.expert/explorer/public/account/GD5VGEX4KIJ3DFVZZT3RPBP3KKOGGMOHK7BK6EOYWQ3FSXJUKDR3WHZ4), which is also the controller's administrator |
| First deposit made | 2 January 2027 at 12:54:16 UTC, in ledger 66320582, by the same account |
| First deposit | 1,000 XFN and 1,000 XLM, for 1,000 shares: an opening price of 1 XLM for 1 XFN |
| Transaction that created it | [`2dcf8b9d…`](https://stellar.expert/explorer/public/tx/2dcf8b9d0fca3d7f133069b01698b334444013899ced7f5f86572cb1b2ae11a1) |
| First deposit's transaction | [`767b9129…`](https://stellar.expert/explorer/public/tx/767b91296a8790d9f8c1ea608a7aa25078a0d48fdc58e59ecc0142478492dae9) |

The pool belongs to the network, not to the contracts in this folder: the controller has no part in it and cannot
stop, change or drain it. Anyone can trade in it or add to it at the price it has at that moment. What it holds and
its price change with every trade, so only the first deposit is written here. The shares of that deposit are in the
deployer's account, so its one key can take that liquidity out; move them with the rest of the governance. See
[Liquidity pools](#liquidity-pools) for the two scripts.

## The token

| Property | Value |
| --- | --- |
| Code | `XFN` |
| Decimals | 7, like every classic asset. The contracts and the bridge count in 6 |
| Supply | At most 2,000,000,000 XFN, enforced by the controller |
| Can be frozen or taken back | No. The issuer is locked with these flags off |
| Upgradeable | No. Neither contract has an owner key or a way to replace its code |
| Bridge fee | 0 by default, at most 2%, taken from bridge mints. Raising it takes two days |
| Issuer account | Locked after deployment: nobody can sign for it, so its flags and its home domain never change |
| Name, description and logo | From `https://token.fortisnet.io/.well-known/stellar.toml`, which the issuer's home domain names. See [Metadata](#metadata) |

A classic asset is known as `XFN:<issuer>`: the code and the issuer's account. Its
[asset contract](https://developers.stellar.org/docs/tokens/stellar-asset-contract) is how Soroban contracts hold and
move it, with the standard token interface ([SEP-41](https://stellar.org/protocol/sep-41)); its address follows from
the asset and is the same for everyone. The controller is that contract's administrator, which is the only role
that can mint. The administrator of a classic asset could also freeze a holder or take XFN back, but only if the
issuer had set the flags for it. They are off, the issuer is locked, and the controller has no function that would
use or pass on these powers.

## Who can do what

| Role | Can | Held by |
| --- | --- | --- |
| Administrator | Propose and activate: a bridge, a chain, a higher limit for one mint, a new administrator, a higher bridge fee up to 2%, each after two days. At once: lower that limit, remove the bridge, lower the bridge fee, name its treasury, appoint the pauser, unpause, send out assets that reached the controller by mistake | One account or contract; handed over in two steps, and the new one accepts in person |
| Pauser | Pause bridge mints and cancel waiting proposals, except a handover of the administration. Never unpause or change anything | The administrator at first |
| Bridge | Mint what was burned on the other chain, once for each burn, and burn what is sent there | One contract at a time, appointed by proposal |
| Bridge administrator | Propose new validators or a new bridge administrator after two days, pair the bridge once, appoint the guardian, send out XFN that reached the bridge without `lock` | One account or contract |
| Bridge guardian | Cancel the bridge's waiting proposal of new validators | The bridge administrator at first |
| Anyone | `mint_genesis` once, to the recipient fixed at deployment; activate a proposal that is due; finish a transfer with valid certificates; refund a transfer after its deadline | |

Nobody can mint outside these rules, raise the cap, freeze a holder or take XFN back: not the administrator, and not
the issuer, which is locked.

What gives more power or takes more from holders waits two days: a bridge, a chain, a higher limit, a higher fee, a
new administrator. What only takes away works at once: pausing, removing the bridge, lowering the limit or the fee.
A fee is raised with `propose` and `Proposal::BridgeFee`, after the treasury is named with `set_bridge_fee`; the two
days give transfers that are on their way time to finish at the old fee. They are notice, not a guarantee: a
transfer that is still open when the raise takes effect is minted at the new fee, or not at all if that leaves less
than the minimum its sender set. Only the administrator can withdraw a handover; a pauser that could would be able
to keep the administration where it is.

An immediate step back also withdraws the raise that was waiting, as on Algorand and Hedera: lowering the limit
withdraws a proposed higher limit, removing the bridge withdraws a proposed bridge, and lowering the fee or taking
the treasury away withdraws a proposed higher fee. What was just taken away does not come back by a proposal made
before it; it has to be proposed again and wait its two days. On a handover the administrator that leaves keeps nothing: its waiting proposals are
void, and the pause role moves with it unless another pauser was appointed.

## Metadata

Stellar keeps no description or logo of an asset. The issuer account names a home domain, and wallets and explorers
read `https://<home domain>/.well-known/stellar.toml` ([SEP-1](https://stellar.org/protocol/sep-1)) for the asset's
name, description and logo. XFN's home domain is `token.fortisnet.io`.

**The home domain is permanent.** It is set on the issuer, and the issuer is then locked. So
`https://token.fortisnet.io/.well-known/stellar.toml` has to stay online for good, served with
`Access-Control-Allow-Origin: *`, because wallets read it from the browser. The ledger holds no hash of the file, so
what it says can be corrected later; its address cannot.

The file names the issuer, so it is written once the issuer account is chosen:

```sh
node deploy/metadata.mjs --write G...   # writes metadata/stellar.toml for this issuer
node deploy/metadata.mjs G...           # the file here is the one this issuer needs
node deploy/metadata.mjs G... --live    # and the website serves exactly it, to any other website
```

It says: code `XFN`, the issuer, the name `FortisNet Token`, the description every chain uses, at most
2,000,000,000 XFN, not anchored to another asset, and the logo `https://token.fortisnet.io/assets/xfn-token.png`.
The logo is a PNG, as SEP-1 asks, and is the file the Algorand asset uses, which never changes. Publish the file
from the token-page repository before deploying: on the public network `deploy.mjs` refuses to set the home domain
or lock the issuer until the website serves it. `--live` also fetches the logo and compares it with the known file.
The scripts accept a Stellar address only with its checksum, so a mistyped issuer is refused, not written into
the file.

## Differences from the EVM token

The governance rules are the same: one genesis mint, two-day proposals with a seven-day window, a limit for each mint, a
chain registry, a pause, and one mint for each source burn. These parts differ because Stellar works differently:

| EVM token | On Stellar |
| --- | --- |
| Transfer fee | **Not possible** for a classic asset |
| Genesis minted in the constructor | `mint_genesis`, once, after the administrator has a trustline |
| `permit` | Not needed: Soroban has its own authorization |
| `totalSupply` | `supply` of the controller. XFN that holders burn themselves is not subtracted, so the real supply is never higher |
| Any recipient | Accounts (`G...`) with a trustline to XFN |

**Trustlines.** `register` refuses a transfer whose recipient has none. If the trustline is removed or its limit is too low
when the mint comes, the mint fails and can be repeated once that is fixed.

**The issuer is never a recipient.** On Stellar, XFN sent to its issuer is destroyed. The controller and the bridge
refuse the issuer as the recipient of a bridge mint and as the fee treasury. A holder can still send their own XFN to
the issuer in a payment; that burns it, like the asset contract's `burn`.

**Exchanges.** The protocol has no place for a memo. Do not send to an exchange that needs one; send to your own account first.

**A bridged amount** always has 6 decimals, so the seventh cannot be bridged.

## What Stellar refuses before the burn

A transfer to Stellar is registered here before it is burned on the other chain. Registration is the last moment the
sender can still be refunded there, so `register` refuses what the controller would not mint at that moment:

| Refused when | Error |
| --- | --- |
| Mints are paused, this bridge is not the appointed one, or a bridge fee is set whose treasury cannot hold XFN | `MintingClosed` |
| The amount is above the limit for one mint | `InvalidAmount` |
| The recipient has no trustline to XFN, is the issuer, or the supply cap leaves no room | `RecipientCannotReceive` |

The bridge asks the controller for this with `mintable_by` and `can_receive`, which anyone can call. It is a check at
one moment. What changes between registration and the mint is not seen: a pause, a bridge that is removed, a limit
that is lowered, a trustline that is closed. Such a transfer is burned on the other chain and is minted here only
once the cause is undone, so after pausing, removing a bridge or lowering the limit, look for transfers that were
already registered. `mint_inherited` reads no registration; see [Replacing the bridge](#replacing-the-bridge).

## Build and test

Needs Rust, which installs the pinned version by itself, and the
[Stellar CLI 30.1.0](https://github.com/stellar/stellar-cli/releases/tag/v30.1.0). The live test also needs Docker and Node.js 22+.

```sh
cargo test --locked
node --test deploy/*.test.mjs
./build.sh
./integration/run.sh
```

| Test | Covers |
| --- | --- |
| `controller/src/test.rs`, `bridge/src/test.rs`, `protocol/src/test.rs` | The contracts in the SDK's simulator: every rule of the controller and the bridge, with real signatures, and the protocol's hashes against the vectors the EVM bridge computes |
| `deploy/metadata.test.mjs` | The info file, and that it is accepted only when a website serves exactly it, and the logo, to any other website; Stellar addresses with their checksums |
| `deploy/attestation.test.mjs` | The lookup of a build's attestation, against a stand-in for GitHub |
| `deploy/pool.test.mjs` | What the pool scripts compute before they send: amounts in seven decimals, the pool's address, prices that fit the network's numbers, and whether the account can pay |
| `deploy/wallet.test.mjs` | The accounts script with the real CLI: two accounts, secrets in a private file and never printed, nothing overwritten |
| `integration/live.mjs` | The compiled contracts on a real Stellar network in Docker, deployed by `deploy.mjs` and checked by `verify.mjs`: the locked issuer, trustlines, both directions of the bridge with the largest validator groups, a bridge replacement, the refusals above, and XFN in the network's own liquidity pool, opened and topped up with the two pool scripts: a first deposit, a swap each way, a second deposit and a withdrawal |

The unit tests reach every line, branch and function of the three contracts' code:

| | Lines | Branches | Functions |
| --- | --- | --- | --- |
| Controller | 414 of 414 | 138 of 138 | 46 of 46 |
| Bridge | 478 of 478 | 154 of 154 | 44 of 44 |
| Protocol | 124 of 124 | 10 of 10 | 18 of 18 |

To measure it again:

```sh
cargo install cargo-llvm-cov && rustup toolchain install nightly -c llvm-tools-preview
cargo +nightly llvm-cov --workspace --branch --summary-only
```

Branch coverage needs a nightly compiler; without `+nightly` and `--branch` the pinned compiler measures lines and
functions. Two checks cannot be reached through the contracts' own functions and are tested with a stand-in: an
asset contract that does not answer like a classic asset's, and a bridge proposal written straight into storage.

## Deploy

The Stellar CLI signs; the deployment script never sees a key. `node deploy/wallet.mjs` makes the two accounts a
deployment needs, as identities of the CLI: `xfn-deployer`, which pays, and `xfn-issuer`, which the asset is named
after. It also writes their secret keys and the 24 words each comes from to `deploy/.env`, which only you can read
and which is not part of the repository: keep a copy offline, and import a key into a wallet from it. It shows the
two addresses and never a secret, and it never overwrites a `.env` or an identity that is there.

Both accounts need XLM. The issuer's XLM stays in it for good once it is locked, so give it little: it needs the
network's minimum of 1 XLM and almost nothing for fees. On the public network the token's deployment cost the
deployer 30.68 XLM, of which 30.49 XLM was the one transaction that stores the controller's code; the bridge's code
is larger and will cost more. A local network is no guide to this: there the same deployment cost under 2 XLM.

```sh
node deploy/wallet.mjs                    # once: makes both accounts and shows their addresses; send XLM to both
node deploy/wallet.mjs --account mainnet  # have they arrived? what each holds, and whether the issuer is locked
node deploy/metadata.mjs --write $(stellar keys public-key xfn-issuer)   # the info file; publish it, see Metadata
git tag xfn-stellar-v1.0.0 && git push origin xfn-stellar-v1.0.0          # has GitHub attest the build; see Verified build
node deploy/deploy.mjs token testnet --admin G... --issuer xfn-issuer --deployer xfn-deployer
node deploy/deploy.mjs bridge testnet --admin G... --deployer xfn-deployer --remote-chain 11155111 \
  --validators-a 0x...,0x...,0x... --quorum-a 2 --validators-b 0x...,0x...,0x... --quorum-b 2
```

Each shows its plan; add `--broadcast` to send. A run that was interrupted is finished by running it again. The
genesis supply (`--genesis`, default 10,000,000) goes to the administrator, which should be a multisig.

`token` ends by locking the issuer. **That cannot be undone**, so the script first proves that the controller already
controls the asset. The record, `deploy/deployments.json`, names the transactions that set the home domain, deployed
the controller, handed the asset over and locked the issuer. The genesis mint comes later and anyone may send it:
running the same command again afterwards sends nothing, finds that transaction and adds it with its ledger and
time. `verify.mjs` lists them. Before it sends anything it requires a fresh issuer: no flags, no other signers, and no XFN
issued yet, counted in accounts, claimable balances, liquidity pools and contracts. On the public network it also
requires the info file to be online, twice: before it sets the home domain and again before it locks.

The administrator should be a multisig account or a contract. On the public network the script refuses an
administrator that one key controls, unless given `--allow-single-key-admin`.

### Choosing the asset contract's address

The address of the asset's contract follows from the network, the code `XFN` and the issuer, and from nothing else:
the deployer has no part in it. So the only way to choose how it looks is to make issuer keys until one gives the
pattern. [`deploy/vanity.c`](deploy/vanity.c) does that. It is one C file with no dependencies.

```sh
cc -O3 -pthread -o vanity deploy/vanity.c
./vanity test                                       # its arithmetic and hashes, against published values
./vanity search CD6 BC464 16 deploy/.env.issuer     # beginning, end, threads, file for the secret key
node deploy/wallet.mjs --issuer-from deploy/.env.issuer
```

An address is written in base 32, `A`-`Z` and `2`-`7`, so it has no `0`, `1`, `8` or `9`, and the `d608f...bc464`
of XFN on other chains cannot be had exactly. A contract's address begins with `C` and then one of `A`-`D`. Every
further character makes the search 32 times longer: `CD6...BC464` is one try in about 4 billion, which a laptop
with 16 threads finds in about 45 minutes on average, at some 1.6 million tries a second.

The search writes the issuer's secret key to the file, which only you can read and which git ignores, and prints
only the issuer's address and the asset contract's. Before it starts it checks itself against the test vectors of
RFC 8032 and FIPS 180-4 and against two addresses the Stellar CLI computed. What it finds is easy to check
elsewhere, and `wallet.mjs --issuer-from` does: it gives the key to the Stellar CLI as the identity
`xfn-issuer-vanity`, beside the issuer made before, and refuses a key whose address is not the one the file names.
Deploy with `--issuer xfn-issuer-vanity`. Such an issuer has a secret key and no seed words, which it does not
need: it is locked at the end of the deployment.

### Checking it

```sh
node deploy/verify.mjs mainnet
node deploy/verify.mjs mainnet --admin G... --bridge C...   # fail unless these are the administrator and the bridge
```

[`deploy/verify.mjs`](deploy/verify.mjs) reads only and needs no key. It takes the addresses and the hash of the
code from `deploy/deployments.json` and checks what is permanent: that the code on the network is the recorded one,
the locked issuer, its flags and home domain, the info file and logo on the website, who administers the asset, and
that no more XFN exists than the controller has minted. It shows, without judging them, the administrator, the
pauser, the bridge, the pause, the limit, the fee and the supply: what the controller counts in six decimals, and
what exists on the ledger in Stellar's seven.

The contracts cannot be upgraded, so the recorded hash is the measure for good. The script also builds this checkout
and says whether it gives the same code. Years on it may not, because the repository has moved on; the record names
the commit, the compiler and the CLI that do. `--no-build` skips that step and needs no Rust.

Then the administrator:

1. Adds a trustline to XFN and calls `mint_genesis`.
2. Appoints a pauser with `set_pauser`.
3. Proposes the other chain and the bridge (`Chain`, `BridgeMinter`) on the controller. On the other chain's token, proposes
   this chain with type 2 and its bridge.
4. Two days later, activates all four and pairs both bridges. Pairing is permanent; check the addresses first.

## Verified build

Stellar has no service that compiles a contract's source for an explorer. Its way to tie the code on the network to
its source is [SEP-55](https://github.com/stellar/stellar-protocol/blob/master/ecosystem/sep-0055.md), still a draft:

1. **The contract names its repository.** [`build.sh`](build.sh) writes two entries into each contract:
   `source_repo=github:FortisNet/contracts` and `home_domain=token.fortisnet.io`. They are part of the Wasm and of
   its hash, so every build goes through that script. `stellar contract info meta --contract-id C...` shows them.
2. **GitHub attests the build.** Pushing a tag `xfn-stellar-v<version>` runs
   [the release workflow](../../.github/workflows/stellar-release.yml). It builds both contracts with `build.sh`,
   has GitHub sign an attestation that a workflow of this repository built these exact files from that commit, and
   attaches them to a draft release.
3. **Anyone looks it up by the hash.** An explorer, or anyone, takes the hash of the code on the network, reads
   `source_repo` from it, and asks GitHub for the attestation of that hash:
   `https://api.github.com/repos/FortisNet/contracts/attestations/sha256:<hash>`. It names the commit.

The contracts cannot be replaced, so this is decided before deployment. On the public network `deploy.mjs` deploys a
build only if GitHub has attested that hash for the commit that is checked out, built by the release workflow from
a release tag, and only once GitHub's own tool, `gh attestation verify`, has accepted the attestation's signature
for that workflow, commit and tag. So the GitHub CLI is needed for a deployment to the public network. The record
keeps the commit and tag.

Several commits can build the same contract file, because a change to a README changes no contract, and each
tagged build gets its own attestation. The script asks for all of them and takes the one of the commit it deploys,
so their order at GitHub does not matter. If the file is attested only from other commits, it names them. So the order is: commit, push the tag, wait for the workflow, deploy from that commit. The build is
pinned (compiler, SDK, CLI, lockfile), and CI prints the hashes of the same build on every change, so a build here
and the workflow's give the same file; if they ever do not, the script refuses, and nothing is deployed.

`verify.mjs` shows what GitHub attests of the code on the network: every release build of that file, and whether
the signature holds for the file as the network has it. It keeps three answers apart: yes, no, and could not be
asked, which is what a GitHub outage or a missing GitHub CLI gives. To check by hand, download the file from the
release and run `gh attestation verify xfn_controller.wasm --repo FortisNet/contracts`.

What this does and does not say: it shows which commit a GitHub workflow built the code from. It does not say the
code is safe, and it rests on GitHub, which keeps attestations as long as the repository exists. Whether an
explorer shows a "verified" mark is the explorer's doing; StellarExpert reads these attestations, and that has not
been tried with this contract, which is not deployed yet.

## Connecting to the hub

[`InterledgerHub`](../evm/docs/hub.md) is one contract on one EVM chain with a route to every other chain. Paired with
it, Stellar reaches them all. To the Stellar bridge the hub is a bridge like any other, so the steps above hold, with
these differences:

- `--remote-chain` is the hub's chain, and `set_counterpart` on Stellar takes the hub and the XFN token there.
- On the hub there is no bridge to deploy and no pairing. Its administrator opens a route with `proposeRoute` and,
  two days later, `activateRoute`: this chain's ID, the Stellar bridge's `party`, the asset contract's 32 bytes as the
  token, both groups of validators, a daily limit.
- **Declare Stellar's genesis supply in that route, once**, as `limits.addedSupply`: 10,000,000 XFN unless `--genesis`
  said otherwise. The hub lets a chain send back only what it knows to be there. Left at zero, none of the genesis
  supply can leave Stellar: the hub refuses such a transfer before anything is burned.
- The hub limits what arrives from Stellar within a day. The Stellar side has a limit for one mint and no daily one.

The Stellar bridge is tested against the EVM bridge's own hashes and certificates, not against the hub contract
itself, which is Solidity; the hub treats every route alike.

## Replacing the bridge

A bridge is paired for good, here and on the other chain, so a new bridge here comes with a new bridge there. The
controller's rules are the same as the EVM token's: one bridge can mint, and a bridge that is replaced can no longer
mint or burn from that moment. What was on its way to it is finished by the new bridge, which is deployed knowing the
one it replaces.

1. Have the validators stop signing `LOCK_FINALIZED` for the old bridge, here and on the other chain, so that nothing
   new sets out for it.
2. In `deploy/deployments.json`, rename the entry `bridge` to `previousBridge`. Then deploy the new bridge with
   `deploy.mjs bridge`, which shows what it replaces, and pair it with the new bridge on the other chain.
3. On the controller, propose the new bridge as `BridgeMinter` and activate it two days later.
4. A transfer that was burned on the other chain for the old bridge is minted by the new one with `mint_inherited`,
   once both groups of the new bridge's validators sign `BURN_FINALIZED` for it under the new bridge's domain. Its ID
   is still the old one, and the controller mints an ID once, so neither bridge can mint it twice.
5. What is locked in the old bridge for the other chain can no longer be burned and is refunded after its deadline.

The old bridge and its validators have no power left after step 3. A new bridge inherits only from the one bridge it
replaces, so let everything that was on its way to an earlier one arrive before replacing a bridge a second time.

Validators of the new bridge must check such a burn on the old bridge of the other chain. `mint_inherited` reads no
registration, so the recipient's trustline is checked only by the mint itself, which can be repeated once it is there.

## Storage and rent

Contracts on Stellar pay rent for what they store, as a lease on each entry that anyone can extend. An entry whose
lease lapses is archived, not deleted: it cannot be read or replaced until someone restores it, which anyone can do
by paying for it. Nothing here can be lost or replayed through that.

| What | Kept as | Lease |
| --- | --- | --- |
| The controller's and the bridge's settings and code | Instance storage | Extended to the longest the network allows on every use of the contract |
| A mint, a source burn, a deposit, a registration, a waiting proposal, a registered chain | Persistent entries | Set to the longest the network allows when written |
| Holders' XFN | Trustlines of their accounts | Classic ledger entries: no lease |

The longest lease is about six months on the public network today. So a contract that nobody uses for longer than
that is archived, and the first transaction that needs it restores it and pays for that; wallets and the CLI do this
by themselves. Old transfer records are archived in the same way and stay so unless someone tries to use the same
transfer again, which restores the record and is then refused by it.

There is nothing to fund ahead of time, unlike on Hedera: the rent is paid by whoever uses the contract, in the fee
of their transaction. The locked issuer account needs no upkeep.

`verify.mjs` only simulates calls, and a simulation extends no lease. To extend one without using the contract,
anyone can run `stellar contract extend --id C... --ledgers-to-extend N --source-account NAME`, which pays for it.

## Liquidity pools

XFN is a classic asset, so it trades on Stellar's order book and in its built-in liquidity pools as it is: a pool
needs nothing from the controller, and the controller cannot stop, change or drain one. Whoever adds to a pool needs
a trustline to the pool's shares as well as to XFN. XFN in a pool counts as existing; `verify.mjs` includes it.
Pools of other protocols, built as Soroban contracts, hold XFN through its asset contract; none has been tried.

The network has one pool for a pair of assets, with a fee of 0.3%, and its address follows from the pair: it is
known before the pool exists. Two scripts work with the pool of XFN and XLM from the deployer's account. Both show
their plan and send nothing unless given `--broadcast`, and the Stellar CLI signs with the identity `xfn-deployer`.

```sh
node deploy/deployer_create_pool.mjs mainnet --xfn 1000 --xlm 1000 --broadcast   # once: opens the pool
node deploy/deployer_topup_pool.mjs mainnet --xfn 500 --broadcast                # later: adds to it
```

**Opening it**, with [`deploy/deployer_create_pool.mjs`](deploy/deployer_create_pool.mjs). It gives the account a
trustline to the pool's shares and makes the first deposit. That deposit sets the opening price: `--xlm` divided by
`--xfn` is what one XFN costs in XLM, so choose both with care. It happens once: the script refuses when the record
already has a pool, when the pool on the network already holds anything, or when the account lacks the XFN, the XLM
or the reserve. A run that was interrupted after the trustline is finished by running it again.

**Adding to it**, with [`deploy/deployer_topup_pool.mjs`](deploy/deployer_topup_pool.mjs). A pool takes both assets
in the proportion it holds at that moment, so adding does not move its price. Only the XFN is named; the script
works out the XLM that goes with it and shows both. The price can move between the plan and the deposit:
`--slippage`, 0.5 unless told otherwise, is how many percent it may, and beyond that the network refuses the
deposit and takes nothing. It adds only to the pool in the record, from the account that opened it.

Both write to `deploy/deployments.json`: the pool, the account, and each deposit with its transaction and amounts.
Taking liquidity out has no script here; any Stellar wallet does it, or
`stellar tx new liquidity-pool-withdraw`. The live test opens a pool with the first script, swaps each way, adds to
it with the second, and withdraws.

## Known limits

- These contracts have had an internal review and tests on a local Stellar network. They have not had an independent
  audit or a run on the Stellar test network. Do both before the public network.
- The limit for one bridge mint is not a limit over time, as on every other chain. `pause` is the control for a
  bridge that misbehaves.
- The info file is not anchored on the ledger: the issuer holds its home domain, not a hash. Whoever controls
  `token.fortisnet.io` controls what wallets show for XFN, though not the asset.
- SEP-55 is a draft. The release workflow and the lookup were tried once with a trial tag, on 2 January 2027: GitHub
  attested both files, they were byte for byte a build made on another machine, and `gh attestation verify`
  accepted them. No explorer has been tried, because nothing is deployed.
- That wallets and explorers take the name and logo from the info file is SEP-1 and their own documentation's word;
  it has not been tried with this asset. Try it on the test network first.
- A bridge fee with a treasury that cannot hold XFN stops bridge mints until the fee or the treasury is changed.
  Registration refuses new transfers in that state; one that was registered before waits.
- Recipients of a bridge transfer are accounts, never contracts, and there is no memo: an exchange's shared deposit
  account cannot be a recipient.
- Registration sees that the recipient has a trustline, not how much room it has: the asset contract reports a
  balance and no limit. A trustline that is too full delays the mint until the recipient raises its limit. Whoever
  relays transfers, or a wallet that starts one, can read the limit, the balance and the buying liabilities from
  Horizon and should warn before the transfer is sent.
- `supply` counts what the controller minted less what the bridge burned. XFN that holders burn themselves is not
  subtracted, so it is an upper bound, and `verify.mjs` shows the XFN in existence beside it.
