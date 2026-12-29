# FortisNet Token on the XRP Ledger

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on the XRP Ledger is a native
[Multi-Purpose Token](https://xrpl.org/docs/concepts/tokens/fungible-tokens/multi-purpose-tokens) (MPT). The main
network runs no smart contracts, so there is no contract here. Instead, the token uses what the ledger itself
offers, and a library builds and checks each transaction of the bridge protocol.

```text
src/xfn.mjs       The token's settings, the bridge's transactions, and what validators check before signing
deploy/           Issues XFN and hands the issuing account to the validators
test/             Unit tests
integration/      Everything above on a real XRP Ledger server
```

## Who controls it

> **The validators control XFN here, without a contract to hold them back.** On the other chains, code decides what
> validators can do, and a change of validators waits two days in public. On the XRP Ledger, enough of them together
> can do anything the issuing account can: mint up to the cap without a burn, or replace the validators at once.
> The ledger's own rules still bind them: they cannot exceed the cap, freeze XFN or take it from holders.

The issuing account's own key is disabled for good. All validators of both groups are its signers, and the number
of signatures it needs is high enough that both groups' quorums are always included. With 2 of 3 in each group, that
is 5 of 6. One lost validator is tolerated, so replace a lost key quickly.

This is as strong as the main network allows today. A proposed feature, smart escrows, could change that.

## The token

| Property | Value |
| --- | --- |
| Ticker, decimals | `XFN`, 6 |
| Supply | At most 2,000,000,000 XFN, enforced by the ledger |
| Can be locked, clawed back, or limited to approved holders | No. These can never be turned on |
| Can be sent, traded and put in escrow | Yes |
| Transfer fee | None, for good. The bridge takes none either |
| Metadata | On the ledger, for good ([XLS-89](https://xls.xrpl.org/)) |

A holder has to opt in once, with `MPTokenAuthorize`, before receiving XFN.

## The bridge

| Step | On the XRP Ledger |
| --- | --- |
| Lock | `EscrowCreate` to the issuer. Its condition is the protocol's hashlock, and a memo holds the transfer |
| Mark processing | Nothing: the escrow itself is the state |
| Burn | `EscrowFinish` with the secret. XFN that reaches its issuer stops existing |
| Refund | `EscrowCancel`, by anyone, after `burnBefore` |
| Register | The issuer creates one ticket, with the transfer in a memo |
| Mint | A payment from the issuer that uses that ticket. A ticket works once, so a transfer cannot be minted twice |
| Cancel registration | The issuer uses the ticket for nothing |

Two things differ from the other chains:

- **Whoever knows the secret can burn.** The ledger cannot check group B's permission. A sender's wallet must keep the
  secret until the transfer is registered on the other chain, and give it only to finish the transfer.
- **A refund is possible only after `burnBefore`**, not after `refundAfter`, because an escrow has one deadline.

Validators must run `verifyLock`, `verifyBurn`, `verifyRefund`, `verifyRegistration` and `verifyMint` on validated
ledgers from their own servers before they sign. `verifyMint` accepts one exact payment and nothing else.
`undeliverable` tells why a recipient could not be paid; check it before registering.

## Build and test

Needs Node.js 22+. The live test also needs Docker.

```sh
npm ci --ignore-scripts && npm test
./integration/run.sh
```

## Deploy

```sh
node deploy/deploy.mjs testnet --admin r... --validators-a r...,r...,r... --quorum-a 2 \
  --validators-b r...,r...,r... --quorum-b 2 --key-file ~/xfn-issuer.secret
```

This shows the plan. With `--broadcast` it issues XFN, and stops twice for you: to fund the new issuing account with 20
XRP, and to let the administrator opt in. Run it again after each. Its last step disables the issuing key.

- `--key-file` holds the issuing key during the deployment and is deleted at the end. Until then, whoever has that file
  can issue XFN.
- `--genesis` is the first supply, in whole XFN (default 10,000,000). It goes to the administrator.
- The administrator is only the first holder. It has no rights over the token.

Then, on the other chain's token, propose this chain with type 3 and its bridge as minter. Two days later, activate
both and pair that bridge.
