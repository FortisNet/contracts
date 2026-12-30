# FortisNet Token on Hedera

[All FortisNet contracts](../../README.md) · [EVM token](../evm/README.md)

XFN on Hedera is a native [Hedera Token Service](https://docs.hedera.com/learn/core-concepts/tokens/hts-overview)
(HTS) token. It has a token ID, works in every Hedera wallet, and transfers at native cost and speed.
It also has an EVM address with the ERC-20 interface, so Solidity contracts and MetaMask can use it.

`FortisNetTokenController` creates the token and is the only account that can change its supply or its
transfer fee. Holders use the token. Only burning, governance and the bridge use the controller.
`InterledgerBridgeHedera` connects it to an `InterledgerBridge` on an EVM chain.

```text
src/FortisNetTokenController.sol   Creates and controls the token
src/InterledgerBridgeHedera.sol    Moves XFN between Hedera and one other chain
test/                              Foundry tests against a mock of HTS
integration/                       The same rules checked on a real Hedera consensus node
deploy/                            Deployment script and its tests
lib/hiero-contracts/               Official HTS interface files
```

`ChainTypes`, OpenZeppelin and forge-std come from `../evm`.

### Why not only the SDK's `TokenCreateTransaction`?

Both create the same kind of native token. The difference is who holds the supply and fee keys. With the SDK
alone, a person or multisig holds them and can mint at any time, up to the cap. Here a contract holds them, so
the rules below bind the administrator too: no minting after genesis except by the bridge, two-day delays, a 2%
fee ceiling, and one mint per source burn. For a token with a fixed supply and no bridge, the SDK alone would be
simpler and cheaper.

## The token

| Property | Value |
| --- | --- |
| Name, symbol, decimals | `FortisNet Token`, `XFN`, 6 |
| Supply | Finite, at most 2,000,000,000 XFN, enforced by the network |
| Admin, KYC, freeze, wipe, pause, metadata keys | None. HTS never lets a missing key be added later |
| Supply key, fee-schedule key | The controller contract, as a `contractId` key |
| HTS treasury account | The controller contract |

Nobody can rename, delete, pause or freeze the token, or take a holder's balance. The two keys work only
while the controller's own code runs. The controller is not upgradeable.

## Differences from the EVM token

Governance is unchanged: the same roles, two-day proposals, per-mint limit, chain registry, bridge pause,
replay protection and 2% fee ceiling. These parts differ because HTS works differently:

| EVM token | On Hedera |
| --- | --- |
| One contract | Two addresses: the token (`controller.token()`) and the controller |
| Genesis minted in the constructor | `mintGenesis()`, once, after the administrator has associated with the token |
| `burn(amount)` | Approve the controller on the token, then call `controller.burn(amount)` |
| `burnFrom` | Not available |
| `burnForBridge` burns the bridge's balance | The same, but the bridge must first approve the controller |
| `permit` | Not available: HTS tokens have no EIP-2612. Use an HTS allowance |
| `FEE_EXEMPT_ROLE` exempts every transfer | Exempts only transfers made through the controller |
| Same address on every chain | A Hedera-specific address |

**Association.** A Hedera account must be associated with a token, or have a free automatic association
slot, before it can receive it. Minting to an EVM address that has never been used creates its account.
`checkDelivery(recipient, amount)` tells whether a mint would succeed now: `22` means yes, and any other value
is the Hedera response code it would fail with, such as `184` for an account that is not associated. Call it
with `eth_call`.

**Transfer fee.** It is zero by default and at most 2%. `setTransferFee` writes a native fractional fee, which
the network then takes out of every transfer, in wallets and contracts alike. HTS itself exempts only the fee
treasury and the controller. A holder of `FEE_EXEMPT_ROLE` avoids the fee by going through the controller:
`transferExempt` to send, and a transfer to the controller followed by `claimExempt` in the same transaction to
receive. The bridge does this by itself. Check that each exchange you rely on supports tokens with fees before
enabling one.

**Fee treasury.** It must stay associated with the token. If it does not, the network refuses every transfer
that owes a fee, and bridge mints revert while the bridge fee is not zero. Anyone can then call
`disableBrokenTransferFee()`, which works only in that situation, to turn the transfer fee off. Bridge mints
resume when the treasury associates again or the administrator changes the treasury or the bridge fee.

## Build and test

```sh
forge test             # unit, fuzz and invariant tests
./integration/run.sh   # starts a Hedera node in Docker, tests against it, removes it
node --test deploy/*.test.mjs   # the deployment script, against Anvil (run `forge build` first)
```

The live test shortens `CONFIG_DELAY` to two seconds in a temporary copy, because a real node's clock cannot
be moved. Nothing else is changed. GitHub runs all three on every push and pull request.

## Deploy

The genesis supply is 10,000,000 XFN. It is fixed at deployment and adds to the 500,000,000 XFN already
issued on the EVM chains. Use `0` instead if supply should arrive only through a bridge.

[`deploy/deploy.mjs`](deploy/deploy.mjs) deploys the contracts and checks the result. It needs Node.js 22+ and an
encrypted Foundry keystore, created with `cast wallet import deployer --interactive`.

```sh
# Check everything and show the plan. Sends nothing.
node deploy/deploy.mjs controller testnet --admin <ADMIN>

# Deploy, check the result, and publish the source on Sourcify, which HashScan reads.
node deploy/deploy.mjs controller testnet --admin <ADMIN> --account deployer --broadcast --verify
```

Before sending, it checks the network and the administrator's Hedera account, shows the highest possible cost, and
refuses a second deployment to the same network unless given `--replace`. Add `--deployer <address>` to also check
that the signer can pay. Afterwards it reads back the code, the token's keys, cap
and treasury, the roles and the fees, and fails if any differs from what was intended. The result is recorded in
`deploy/deployments.json`, which should be committed.

- The administrator must already have a Hedera account, and must be given by that account's own EVM address.
- For mainnet, use `mainnet`. The sources must be committed, the administrator must be a contract (or pass
  `--allow-eoa-admin`), and you confirm in the terminal.
- If the connection drops while sending, look up the deployer on [HashScan](https://hashscan.io). If a contract was
  created, run the command with `--check <address>` in place of the signing options to check and record it.
- `--genesis <XFN>` changes the genesis supply, in whole XFN.
- `HEDERA_RPC_URL` and `HEDERA_MIRROR_URL` replace the public endpoints.

Then:

1. Associate the administrator with the token and call `mintGenesis()`.
2. Give `BRIDGE_MINTER_PAUSE_ROLE` to an emergency multisig and revoke it from the administrator.

The administrator should be a `TimelockController` run by a multisig, for the reasons in the
[EVM README](../evm/README.md). Do not deploy with the SDK's `ContractCreateTransaction` and an admin key:
that key could delete the controller, and with it all minting and burning.

## Connect a bridge

A bridge serves one counterpart chain, and the controller has one bridge minter, so Hedera connects to one chain
in this version. The example uses Ethereum (chain ID 1). The two sides use the same protocol, and the EVM side
is the unmodified `InterledgerBridge`.

1. On the controller, call `proposeChain(1, 1)`: the chain ID, then type `1` for EVM. On the EVM token, call
   `proposeChain(295, 1)` for Hedera. After two days, call `activateChain` with the same chain ID on each.
2. Deploy the Hedera bridge. The script takes the controller from `deployments.json` and proves that it controls
   the token first. Without `--broadcast` it only shows the plan:

   ```sh
   node deploy/deploy.mjs bridge testnet --admin <ADMIN> --remote-chain 11155111 \
     --validators-a <A1>,<A2>,<A3> --quorum-a 2 --validators-b <B1>,<B2>,<B3> --quorum-b 2 \
     --account deployer --broadcast --verify
   ```

   The quorums are the signatures needed from each group. For mainnet, use `mainnet` and `--remote-chain 1`.
3. Deploy `InterledgerBridge` on the other chain with Hedera's chain ID, `295`.
4. Call `setCounterpart(bridge, token)` once on each bridge. It cannot be changed afterwards. Addresses are
   left-padded to 32 bytes. For Hedera, pass `controller.token()` as the token, not the controller.
5. Call `proposeBridgeMinter` with the bridge's address on the controller and on the EVM token. After two days,
   call `activateBridgeMinter` on each. This can run at the same time as step 1.

For testnet, use its chain ID, `296`, and a testnet on the other side.

**Recipients on Hedera.** `registerTransfer` checks that the recipient can be paid before anything is burned on
the source chain. If not, it reverts with `RecipientCannotReceive(recipient, code)` and the deposit stays
refundable. A recipient must be given as the account's own EVM address. For an account with an ECDSA alias,
that is the alias and not the long-zero form of its account ID.

**Rule for validators.** For a burn made on Hedera, `transactionReference` is the 32-byte `transactionHash` that
JSON-RPC returns, and `index` is the `logIndex` of the same log. Never use the native 48-byte transaction hash.
Two references for one burn would defeat the check that each burn is minted once.

## Replacing the bridge

A bridge is paired for good, so a new bridge on Hedera comes with a new bridge on the other chain. The controller
has one bridge minter, as the EVM token does: when the new bridge is appointed, the old one and its validators lose
all power at once.

1. Deploy the new bridge with two more options, both as 32-byte values: `--predecessor`, the old bridge on Hedera
   (its EVM address left-padded), and `--predecessor-counterpart`, the bridge on the other chain that the old one
   was paired with. Add `--replace`. They are permanent and can be read back as `predecessor()` and
   `predecessorCounterpart()`.
2. Deploy the new bridge on the other chain in the same way, pair the two with `setCounterpart`, and have the
   validators stop signing `LOCK_FINALIZED` for the old pair, so that nothing new sets out for it.
3. Call `proposeBridgeMinter` with the new bridge and, two days later, `activateBridgeMinter`.

After that:

- A transfer that was burned on the other chain for the old bridge is minted by the new one with
  `mintInherited(transfer, evidence, certificate)`. Both validator groups of the **new** bridge sign `BURN_FINALIZED`
  for the transfer's unchanged ID. They must check the burn on the old source bridge, and that the old bridge here
  has not minted it.
- The controller mints a transfer ID once and a source burn once, whichever bridge asks, so nothing is minted twice.
- What is locked in the old bridge can no longer be burned. It is refunded after its deadline, less the transfer
  fee if one is set.
- A bridge inherits from one bridge only. Let everything on its way to the old bridge arrive before replacing a
  bridge a second time.

## Known limits

- These contracts have had an internal review, Slither, and tests on a local Hedera node. They have not had an
  independent audit or a testnet run. Do both before mainnet.
- `disableBrokenTransferFee` tests with a mint of one base unit, so it cannot work while the supply is exactly at
  the cap. The administrator can still change the fee or the treasury.
- If the bridge loses the minter role while a transfer fee is set, its refunds still work but pay that fee.
