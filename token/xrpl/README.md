# FortisNet Token on the XRP Ledger

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on the XRP Ledger is an [issued token](https://xrpl.org/docs/concepts/tokens/fungible-tokens/trust-line-tokens),
the ledger's classic kind: the currency code `XFN` together with the account that issues it. The main network runs
no smart contracts, so there is no contract here. The token uses what the ledger itself offers, a library builds and
checks each transaction, and scripts deploy and check it.

It is not deployed on the main network yet.

```text
src/xfn.mjs       The issuer's settings, the bridge's transactions, and what signers check before signing
deploy/           wallet, deploy, verify, metadata (the domain file), handover (issuer to its signers), vanity.c
test/             Unit tests
integration/      Everything above on a real XRP Ledger server with the main network's features
```

## Why an issued token

The ledger has a newer kind, the Multi-Purpose Token, whose supply cap the ledger itself enforces. On the main
network today it cannot be traded on the ledger's exchange or put in a liquidity pool: the amendment for that is
not enabled. An issued token trades there now, and every wallet shows it. That is why XFN is one. The price is
listed under [What the ledger does not enforce](#what-the-ledger-does-not-enforce).

## The token

| Property | Value |
| --- | --- |
| Name | The currency `XFN` issued by the issuer account. Both together identify it; the code alone does not |
| Decimals | 6, as on every chain. The ledger keeps amounts as decimal numbers with 16 significant digits, so every amount up to the cap is exact |
| Supply | At most 2,000,000,000 XFN. Kept by the issuer's signers, not by the ledger |
| Freezing one holder | Impossible, for good (`NoFreeze`) |
| Taking XFN back | Impossible, for good: it can no longer be turned on |
| Approval of holders | Not needed |
| Transfer fee | None. The bridge takes none either |
| Trading | On the ledger's exchange and in its liquidity pools |
| Domain | `token.fortisnet.io` |

A holder needs a trust line before receiving XFN: one `TrustSet` transaction, which wallets offer as "add token".
It locks 0.2 XRP of the holder's reserve while it exists.

## Who controls it

The issuer account is the token. Whoever can sign for it can create XFN.

- **After deployment** the issuer has one key, in `deploy/.env`. Keep that file offline.
- **After the handover** the issuer's own key is disabled and only its signers together can act. They are either a
  plain multisig, or the bridge's two validator groups with a quorum that always includes the quorum of each group
  (with 2 of 3 in each, 5 of 6).

> **Nothing on the ledger holds the signers back.** On the other chains a contract decides what the bridge can do,
> and a change waits two days in public. Here, whoever signs for the issuer can do at once anything the issuer can.

### What the ledger does not enforce

| Rule | Who keeps it |
| --- | --- |
| The cap of 2,000,000,000 XFN | The signers: `undeliverable` refuses a mint that would pass it. Anyone can watch the supply with `verify.mjs` |
| XFN is created only for XFN burned elsewhere | The signers, with the `verify…` functions |
| A transfer is registered once | The signers: `wasRegistered` reads the issuer's whole history |
| No global freeze | Nobody. The signers could freeze all XFN at once, and with `NoFreeze` set that could never be undone |
| The signers stay the same | Nobody. The signers can replace themselves, or turn the issuer's own key on again |

What the ledger does enforce: no single holder can be frozen, no XFN taken back, no transfer fee unless the
signers set one (`verify.mjs` checks it is off), and a ticket mints once.

## Metadata

The ledger keeps no name or logo of an issued token. The issuer names the domain `token.fortisnet.io`, and wallets
and explorers read `https://token.fortisnet.io/.well-known/xrp-ledger.toml`, which names the issuer back
([the ledger's format](https://xrpl.org/docs/references/xrp-ledger-toml) and
[XLS-26](https://github.com/XRPLF/XRPL-Standards/tree/master/XLS-0026-iou-token-metadata)).

```sh
node deploy/metadata.mjs mainnet --write   # writes metadata/xrp-ledger.toml for the recorded issuer
node deploy/metadata.mjs mainnet --live    # the website serves exactly it, with the logo
```

The file can be corrected at any time, because the ledger holds no hash of it. It must be served with
`Access-Control-Allow-Origin: *`.

## The bridge

| Step | On the XRP Ledger |
| --- | --- |
| Lock | `EscrowCreate` of XFN to the issuer. Its condition is the protocol's hashlock, and a memo holds the transfer |
| Mark processing | Nothing: the escrow itself is the state |
| Burn | `EscrowFinish` with the secret. XFN that reaches its issuer stops existing |
| Refund | `EscrowCancel`, by anyone, after `burnBefore` |
| Register | The issuer creates one ticket, with the transfer in a memo |
| Mint | A payment from the issuer that uses that ticket. A ticket works once, so a transfer cannot be minted twice |
| Cancel registration | The issuer uses the ticket for nothing |

What differs from the other chains:

- **Whoever knows the secret can burn.** The ledger cannot check group B's permission. A sender's wallet must keep the
  secret until the transfer is registered on the other chain, and give it only to finish the transfer.
- **A refund is possible only after `burnBefore`**, not after `refundAfter`, because an escrow has one deadline.
- **The supply after a burn is the supply when that ledger closed.** The ledger keeps no running total of an issued
  token, so `verifyBurn` takes the issuer's balances of the very ledger the burn is in.
- **A mint can fail after it was registered**, if the recipient removed the trust line or lowered its limit in
  between. The ticket is then used up. Run `undeliverable` again right before signing a mint. There is no way yet to
  register such a transfer a second time.

Signers must run `verifyLock`, `verifyBurn`, `verifyRefund`, `verifyRegistration` and `verifyMint` on validated
ledgers from their own servers before they sign. `verifyMint` accepts one exact payment and nothing else.
`wasRegistered` refuses a server that does not have the issuer's whole history.

## Build and test

Needs Node.js 22+. The live test also needs Docker.

```sh
npm ci --ignore-scripts && (cd ../protocol && npm ci --ignore-scripts)
npm test                   # 25 unit tests
./integration/run.sh       # 53 checks on a real server
```

The live test starts the server the main network runs, with exactly the amendments of
[`integration/mainnet-amendments.txt`](integration/mainnet-amendments.txt): the ones enabled on the main network on
2027-01-02. So it cannot pass because of a feature the main network does not have. It deploys with the scripts here,
opens an XFN/XRP liquidity pool and trades in it, moves XFN both ways, and hands the issuer to ten validators.

Coverage of the unit tests, measured with `node --test --experimental-test-coverage test/*.test.mjs`:

| File | Lines | Branches | Functions |
| --- | --- | --- | --- |
| `src/xfn.mjs` | 100% | 100% | 100% |

The deploy scripts' steps on a ledger are run by the live test, which this measurement does not count.

## Deploy

```sh
node deploy/wallet.mjs                      # makes deploy/.env with two accounts and shows their addresses
node deploy/wallet.mjs --account mainnet    # whether they exist yet and what they hold
node deploy/deploy.mjs mainnet              # the plan; sends nothing
node deploy/deploy.mjs mainnet --broadcast  # asks you to type "mainnet", then deploys
node deploy/verify.mjs mainnet              # checks it all, without any key
```

1. `wallet.mjs` makes the **issuer** and the **deployer**. It never overwrites a file and never prints a secret.
   The seeds in the file import into a wallet such as Xaman.
2. Send XRP to both. The plan says how much each needs: at today's reserves 2.2 XRP. Give the deployer more if it
   will open a liquidity pool.
3. `deploy.mjs --broadcast` refuses an issuer account that has ever sent a transaction. It then sets the issuer's
   domain, lets holders trade XFN and put it in escrow, gives up freezing for good, opens the deployer's trust line
   and sends it the genesis supply (`--genesis`, in whole XFN, default 10,000,000). Every step looks at the ledger
   first and each transaction is written to `deploy/deployments.json` at once, so a run that stopped is finished by
   running it again.
4. Publish the domain file (see [Metadata](#metadata)).

The scripts ask `wss://s1.ripple.com` on the main network; `XRPL_URL` names another server. They refuse a server
that does not say it is on the network you named.

### Choosing the issuer's address

The issuer's address is what people see and compare, so it can be given a chosen beginning and end. An address
follows from the account's key alone, so the only way is to make keys until one fits:

```sh
cc -O3 -pthread -o vanity deploy/vanity.c
./vanity test                                    # its arithmetic and hashes against published values
./vanity bench 10 14                             # tries a second with 14 threads
./vanity search rD6 BC464 14 ~/xfn-issuer.seed   # or search-any-case, which takes a letter in either case
node deploy/wallet.mjs --issuer-from ~/xfn-issuer.seed
```

The seed is written to a file only you can read and is never printed; `wallet.mjs --issuer-from` checks it gives the
address and puts it in `deploy/.env` with a new deployer. Delete the seed file afterwards.

An address always begins with `r`, and the character after it is nearly always one of `pshnaf39wBUDNEGHJKLM4P`.
Every further character makes the search 58 times longer. On a 16-core Apple laptop, at 1.3 million tries a second:

| Pattern | One try in | About |
| --- | --- | --- |
| `…BC464` | 656 million | 8 minutes |
| `rD6…BC464`, letters in either case | 215 billion | 2 days |
| `rD6…BC464` | 873 billion | 8 days |
| `rD68…BC464` | 51 trillion | over a year |
| five characters at each end | 2.9 quadrillion | 70 years |

These are averages: a search can take a third of the time or three times as long.

A search can be stopped and started again with the same command. It keeps its count in `<seed file>.progress` and
goes on counting from there, and each progress line shows the chance that a search this long would have found an
address by now. Every try is a fresh random key, so a restart loses nothing and gains nothing: it carries over the
count, not a head start.

### Handing over the issuer

```sh
node deploy/handover.mjs mainnet --signers r...,r...,r... --quorum 2 --broadcast
# or the bridge's validators:
node deploy/handover.mjs mainnet --validators-a r...,r...,r... --quorum-a 2 \
  --validators-b r...,r...,r... --quorum-b 2 --broadcast
```

The key is given up only once the signers have shown that they can sign:

1. The first run sets the signers and prints a transaction that does nothing.
2. Each signer signs it for multisigning and saves the result in a file.
   `node deploy/handover.mjs mainnet --submit <file> ...` puts them together and sends them.
3. The next run finds that transaction on the ledger, asks once more, and disables the issuer's own key.

Then delete `XFN_ISSUER_SEED` from `deploy/.env` and every backup. The signers together could turn that key on
again, so it must not exist anywhere.

### Checking

`verify.mjs` needs no key. It checks the issuer's settings, that the issuer owns nothing but its signer list and
the tickets of registered transfers (so no offer, no delegation to another account, no other token), that no more
XFN exists than the cap, who can sign, and on the main network that the website serves the domain file.
`--supply 10000000` checks the exact supply. Ask more than one server: one you do not run could answer anything.

## Known limits

- The cap, and everything else in [What the ledger does not enforce](#what-the-ledger-does-not-enforce).
- The issuer needs XRP for its reserve: 0.2 XRP for the signer list and 0.2 XRP for each registered transfer that
  is not minted yet. Watch its balance once a bridge runs.
- Trading can leave a holder with a remainder smaller than 0.000001 XFN. The bridge moves whole units only, and
  the supply is reported rounded up.
- Amendments change the ledger's rules over time. Run the live test with the main network's current amendments
  before any deployment.
