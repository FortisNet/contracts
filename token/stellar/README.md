# FortisNet Token on Stellar

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on Stellar is a classic Stellar asset, so every Stellar wallet, exchange and the network's own market support it.
Two Soroban contracts, written in Rust, decide about new XFN:

```text
controller/     The only one that can create XFN: genesis supply, governance, and what a bridge may mint and burn
bridge/         Moves XFN between Stellar and one other chain
protocol/       The bridge protocol: hashes, certificates and parties
testkit/        Signing for the tests
deploy/         Deployment script
integration/    The whole system on a real Stellar network in Docker
```

The asset's issuer first hands control of the
[asset's contract](https://developers.stellar.org/docs/tokens/stellar-asset-contract) to the controller, and is then
locked for good. After that the controller's code is the only way to create XFN.

## The token

| Property | Value |
| --- | --- |
| Code | `XFN` |
| Decimals | 7, like every classic asset. The contracts and the bridge count in 6 |
| Supply | At most 2,000,000,000 XFN, enforced by the controller |
| Can be frozen or taken back | No. The issuer is locked with these flags off |
| Upgradeable | No |
| Bridge fee | 0 by default, at most 2%, taken from bridge mints |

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

**Exchanges.** The protocol has no place for a memo. Do not send to an exchange that needs one; send to your own account first.

**A bridged amount** always has 6 decimals, so the seventh cannot be bridged.

## Build and test

Needs Rust, which installs the pinned version by itself, and the
[Stellar CLI 30.1.0](https://github.com/stellar/stellar-cli/releases/tag/v30.1.0). The live test also needs Docker and Node.js 22+.

```sh
cargo test --locked
stellar contract build --optimize --locked
./integration/run.sh
```

## Deploy

The Stellar CLI signs; the script never sees a key. `xfn-issuer` and `deployer` are identities in the CLI. Both need XLM.

```sh
node deploy/deploy.mjs token testnet --admin G... --issuer xfn-issuer --deployer deployer
node deploy/deploy.mjs bridge testnet --admin G... --deployer deployer --remote-chain 11155111 \
  --validators-a 0x...,0x...,0x... --quorum-a 2 --validators-b 0x...,0x...,0x... --quorum-b 2
```

Each shows its plan; add `--broadcast` to send. A run that was interrupted is finished by running it again. The
genesis supply (`--genesis`, default 10,000,000) goes to the administrator, which should be a multisig.

`token` ends by locking the issuer. **That cannot be undone**, so the script first proves that the controller already
controls the asset.

Then the administrator:

1. Adds a trustline to XFN and calls `mint_genesis`.
2. Appoints a pauser with `set_pauser`.
3. Proposes the other chain and the bridge (`Chain`, `BridgeMinter`) on the controller. On the other chain's token, proposes
   this chain with type 2 and its bridge.
4. Two days later, activates all four and pairs both bridges. Pairing is permanent; check the addresses first.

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
