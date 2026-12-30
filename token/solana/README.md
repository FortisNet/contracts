# FortisNet Token on Solana

[All FortisNet contracts](../../README.md) · [Bridge protocol](../protocol/README.md)

XFN on Solana is an SPL token, so every wallet and exchange that supports Solana tokens supports it. Two programs,
written in Rust with [Anchor](https://www.anchor-lang.com/), decide about new XFN:

```text
controller/     The only one that can create XFN: genesis supply, governance, and what a bridge may mint and burn
bridge/         Moves XFN between Solana and one other chain
protocol/       The bridge protocol: hashes, signatures and parties
src/xfn.mjs     The client: instructions, accounts and receipts for wallets, relayers and validators
test/           Tests of both programs in Solana's runtime
deploy/         Deployment script
integration/    The whole system on a real validator
```

## The token

| Property | Value |
| --- | --- |
| Name, symbol, decimals | `FortisNet Token`, `XFN`, 6 |
| Program | The original token program, not Token-2022, which fewer exchanges and applications support |
| Supply | At most 2,000,000,000 XFN, enforced by the controller |
| Can be frozen or taken back | No. The token has no freeze authority |
| Upgradeable | No. Both programs are deployed without an upgrade authority |
| Bridge fee | 0 by default, at most 2%, taken from bridge mints |

The name and symbol are in Metaplex's metadata program, which the original token program leaves them to. The
administrator can change them and add a logo. That gives no power over the token itself.

## Differences from the EVM token

The governance rules are the same: one genesis mint, two-day proposals with a seven-day window, a limit for each mint, a
chain registry, a pause, and one mint for each source burn. These parts differ because Solana works differently:

| EVM token | On Solana |
| --- | --- |
| Transfer fee | **Not possible** for an original SPL token. Token-2022 has one, at the price of less support |
| `permit` | Not needed: one transaction can hold several instructions |
| Certificates are part of a call | `certify` first collects the signatures in an account, because a transaction holds only 1,232 bytes. The step uses that account up and returns its rent |
| One contract for each bridge | One program holds several bridges, each an account with its own validators and escrow. The controller accepts one at a time. See [Replacing the bridge](#replacing-the-bridge) |
| Any recipient | A wallet's address. The XFN goes to its associated token account, which the relayer can create |
| Records cost gas | They lock up SOL as rent, paid by whoever opens the transfer. Records are kept for good |

**Recipients.** `register` refuses a token account or a program, a common mistake that would lose the XFN.

**Exchanges.** The protocol has no place for a memo. Do not send to an exchange that needs one; send to your own wallet first.

**Finality.** Validators sign only what has the commitment `finalized`, never `confirmed`.

## Build and test

Needs Rust, Node.js 22+ and the [Solana CLI 4.4.2](https://github.com/anza-xyz/agave/releases/tag/v4.4.2).

```sh
npm ci --ignore-scripts && (cd ../protocol && npm ci --ignore-scripts)
cargo test --locked -p xfn-protocol    # the hashes match the EVM contract's
./build.sh
npm test                               # both programs, in Solana's runtime
./integration/run.sh                   # deployment and transfers, on a validator on this machine
```

## Deploy

The payer's key pair file pays and keeps no power. The programs' own key pairs belong in `deploy/keys/controller.json` and
`deploy/keys/bridge.json`. Git ignores them. **Without them nobody can deploy to the addresses in the source**, so back
them up. After a deployment they are of no use. In a checkout without them, `integration/test-keys.sh` makes others for the live test.

```sh
node deploy/deploy.mjs token devnet --admin ADDRESS --payer id.json
node deploy/deploy.mjs bridge devnet --payer id.json --remote-chain 11155111 \
  --validators-a 0x...,0x...,0x... --quorum-a 2 --validators-b 0x...,0x...,0x... --quorum-b 2
```

Each shows its plan; add `--broadcast` to send. A run that was interrupted is finished by running it again. The genesis
supply (`--genesis`, default 10,000,000) goes to the administrator, which on mainnet has to be the vault of a multisig such
as [Squads](https://squads.so/). Set `SOLANA_RPC_URL` to a server of your own: the public ones are slow for this.

One transaction creates the token, its metadata and the genesis supply and hands the token to the controller. The script
then compares the deployed programs with its own build and checks that nobody can change them.

Then the administrator:

1. Appoints a pauser with `set_pauser`, and a guardian for the bridge with `set_guardian`.
2. Proposes the other chain and the bridge (`Chain`, `BridgeMinter`) on the controller. On the other chain's token, proposes
   this chain with type 2 and its bridge.
3. Two days later, activates all four and pairs both bridges with `set_counterpart`. Pairing is permanent; check the
   addresses first.

## Replacing the bridge

A bridge is paired for good, here and on the other chain, so a new bridge here comes with a new bridge there. The
token's rules are the same as on EVM chains: one bridge can mint, and a bridge that is replaced can no longer mint or
burn from that moment. What was on its way to it is finished by the new bridge, which is created knowing the one it
replaces.

1. Have the validators stop signing `LOCK_FINALIZED` for the old bridge, so that nothing new sets out for it.
2. In `deploy/deployments.json`, rename the entry `bridge` to `previousBridge`. Then create the new bridge with
   `deploy.mjs bridge`, which shows what it replaces, and pair it as above. The bridge program itself is deployed
   already; the new bridge is another account of it.
3. Propose the new bridge as `BridgeMinter` and activate it two days later. The old bridge and its validators have no
   power left from then on.
4. A transfer that was burned on the other chain for the old bridge is minted by the new one (`mintInherited` in
   `src/xfn.mjs`), once both groups of the new bridge's validators attest that burn. Its ID is still the old one, so
   it cannot be minted twice. Its registration stays in the old bridge, with the SOL of its rent.
5. What is locked in the old bridge for the other chain can no longer be burned and is refunded after its deadline.

A new bridge inherits only from the one bridge it replaces, so let everything that was on its way to an earlier one
arrive before replacing a bridge a second time.

Validators of the new bridge must check such a burn on the old bridge of the other chain, and that the old bridge here
has not minted the transfer.
