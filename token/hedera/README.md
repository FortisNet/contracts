# FortisNet Token on Hedera

[All FortisNet contracts](../../README.md) · [EVM token](../evm/README.md)

XFN on Hedera is a native [Hedera Token Service](https://docs.hedera.com/learn/core-concepts/tokens/hts-overview)
(HTS) token. It has a token ID, works in every Hedera wallet, and transfers at native cost and speed.
It also has an EVM address with the ERC-20 interface, so Solidity contracts and MetaMask can use it.

`FortisNetTokenController` creates the token and holds its supply key. Holders use the token. Only burning,
governance and the bridge use the controller. For a time after deployment the token also has an admin key, which is
outside the controller and stronger than it: see [The token's admin key](#the-tokens-admin-key).
`InterledgerBridgeHedera` connects it to one other chain: an `InterledgerBridge` on an EVM chain or, to reach every
chain, the [hub](#connecting-to-the-hub).

| To | Read |
| --- | --- |
| know what the token is and who can change it | [The token](#the-token), [The token's admin key](#the-tokens-admin-key) |
| move from the EVM token's interface | [Differences from the EVM token](#differences-from-the-evm-token) |
| find the live token, its controller and its accounts | [On the main network](#on-the-main-network) |
| deploy it | [Deploy](#deploy) |
| govern it day to day | [Running it](#running-it) |
| understand or connect the bridge | [The bridge](#the-bridge), [Connect a bridge](#connect-a-bridge), [Replacing the bridge](#replacing-the-bridge) |
| judge how far it is tested | [Build and test](#build-and-test), [Known limits](#known-limits) |

```text
src/FortisNetTokenController.sol   Creates and controls the token
src/InterledgerBridgeHedera.sol    Moves XFN between Hedera and one other chain
test/                              Foundry tests against a mock of HTS, with the unmodified EVM bridge and hub
test/helpers/                      The mock of HTS, and two stand-in contracts for the test on a real node
integration/                       The same rules checked on a real Hedera consensus node
deploy/                            Deployment scripts: the deployer's account, the deployment, the check of the
                                   published metadata, `verify.mjs`, which checks the token without a key,
                                   `renewal.mjs`, which gives the controller the HBAR that pays for renewals, and
                                   `token-admin.mjs`, which moves and removes the token's admin key
metadata/                          The token's HIP-405 file and logo, for token.fortisnet.io
lib/hiero-contracts/               Official HTS interface files
```

`ChainTypes`, OpenZeppelin and forge-std come from `../evm`.

### Why not only the SDK's `TokenCreateTransaction`?

Both create the same kind of native token. The difference is who holds the supply key. With the SDK alone, a
person or multisig holds it and can mint at any time, up to the cap. Here a contract holds it, so the rules below
bind the administrator too: no minting after genesis except by the bridge, two-day delays, a 2% ceiling on the
bridge fee, and one mint per source burn. For a token with a fixed supply and no bridge, the SDK alone would be
simpler and cheaper.

## On the main network

XFN is live on Hedera since 1 January 2027, deployed from the release
[`xfn-hedera-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-hedera-v1.0.0), which is commit
[`51afdf1`](https://github.com/FortisNet/contracts/commit/51afdf1b8435cede31a2077c9473f41fa71978f8) of `main`.

### Token on mainnet

| | |
| --- | --- |
| Token ID | [`0.0.11004724`](https://hashscan.io/mainnet/token/0.0.11004724) |
| EVM address, with the ERC-20 interface | `0x0000000000000000000000000000000000A7EB34` |
| Name, symbol, decimals | `FortisNet Token`, `XFN`, 6 |
| Cap | 2,000,000,000 XFN, enforced by the network |
| In existence | 10,000,000 XFN, the genesis supply, minted to the administrator |
| Treasury account and supply key | the controller, `0.0.11004723` |
| Auto-renew account | the controller, `0.0.11004723`, with an auto-renew period of 90 days |
| Admin key | the deployer's public key, below; see [The token's admin key](#the-tokens-admin-key) |
| KYC, freeze, wipe, pause, fee-schedule, metadata keys | none |
| Transfer fee | none |
| Memo and metadata field | `https://token.fortisnet.io/hedera` |

### Controller on mainnet

| | |
| --- | --- |
| Contract ID | [`0.0.11004723`](https://hashscan.io/mainnet/contract/0.0.11004723) |
| EVM address | `0x0556A88f4bEb673268B1E0C4CF3599F3C0DaFA14` |
| Contract | `FortisNetTokenController`, not upgradeable; nobody holds a key that could change or delete it |
| Source | verified, an exact match: see [Verified source](#verified-source) |
| Administrator | the deployer's account, below |
| Bridge | none appointed, so nothing more can be minted |
| Bridge mints | not paused, at most 1,000,000 XFN in one mint |
| Bridge fee | 0%, no fee treasury |
| Pays for the token's renewal | yes; it holds 97 HBAR for that, see [Renewal](#renewal) below |

### The deployer, which is also the administrator

One account deployed the controller, administers it, holds the token's admin key and received the genesis supply.
Its key is in `deploy/.env`, which is not part of the repository.

```text
# Address: 0x7937540a60CaAd75593eF9013112a65e8f902B9A
# Public key: 0x02ffbc9e465e311fe74e5168851cd436ff18106024d82121e49b544dcf3f14de06
# Account ID: 0.0.11004648
```

The three name the same key. The public key is what Hedera records as the token's admin key; the address is a hash
of that public key; the account ID is the number Hedera gave the account when HBAR first arrived at the address. See
it at [HashScan](https://hashscan.io/mainnet/account/0.0.11004648), or with `node deploy/wallet.mjs --account mainnet`.

| Role | Held by the deployer's key today | To become |
| --- | --- | --- |
| Controller's administrator (`DEFAULT_ADMIN_ROLE`) | yes | a multisig, with `beginDefaultAdminTransfer` and, two days later, `acceptDefaultAdminTransfer` |
| Bridge pause (`BRIDGE_MINTER_PAUSE_ROLE`) | yes | an emergency account |
| Recovery (`RECOVERY_ROLE`), which can take out the controller's HBAR | yes | the new administrator, at the handover |
| Token's admin key | yes | a multisig with `token-admin.mjs handover`, and in the end removed |
| Holder of the genesis supply | yes: 9,990,000 XFN, after 10,000 XFN went into the [liquidity pool](#liquidity-pool) | as the governance decides |
| Holder of the pool tokens of the first deposit | yes | as the governance decides |

Until those handovers, this one key is the whole of the governance. Keep a copy of `deploy/.env` offline.

### Transactions

| Step | Transaction | Cost |
| --- | --- | --- |
| Controller deployed, token created | [`0x04006792…`](https://hashscan.io/mainnet/transaction/1798833269.174412104) | 35.58 HBAR |
| Administrator associated with the token | [`0xecdd6b2e…`](https://hashscan.io/mainnet/transaction/1798833280.787801104) | 1.40 HBAR |
| Genesis supply minted | [`0x345da836…`](https://hashscan.io/mainnet/transaction/1798833290.250171104) | 0.12 HBAR |
| Metadata field set, with the admin key | [`0.0.11004648@1798833292.176131379`](https://hashscan.io/mainnet/transaction/1798833306.544668062) | 0.02 HBAR |
| 97 HBAR sent to the controller for renewals | [`0.0.11004648@1798836510.715471991`](https://hashscan.io/mainnet/transaction/1798836515.946315104) | 97 HBAR and the fee |

[`deploy/deployments.json`](deploy/deployments.json) holds the record, and `node deploy/verify.mjs mainnet` checks
all of it against the network; it needs no key.

### Verified source

The controller's code is public and verified: anyone can read the Solidity source of the contract that controls the
token, and be sure it is the code that runs on Hedera.

| | |
| --- | --- |
| Source on HashScan | <https://hashscan.io/mainnet/contract/0.0.11004723/source> |
| Source on Sourcify | <https://repo.sourcify.dev/295/0x0556A88f4bEb673268B1E0C4CF3599F3C0DaFA14> |
| Result | exact match, of the creation code and of the runtime code, since 1 January 2027 |
| Contract | `FortisNetTokenController`, built with Solidity 0.8.37 for the Cancun EVM, optimizer on with 800 runs |

What "verified" means here: [Sourcify](https://sourcify.dev), an independent service, compiled the source of this
repository with the same compiler and settings and got, byte for byte, the code that is on the network at
`0x0556A88f4bEb673268B1E0C4CF3599F3C0DaFA14`. An exact match also covers the compiler's metadata, so the files shown
are the very files that were compiled, comments included. HashScan, Hedera's explorer, reads that result and shows
the contract as verified, with its source files and its functions.

The token itself, `0.0.11004724`, is a native Hedera token and has no code of its own to verify: its rules are the
network's, and its settings are what [Token on mainnet](#token-on-mainnet) lists. Everything that is particular to
XFN, which is who may mint and burn and under what limits, is in the controller, and that is the verified code.

It was published with `node deploy/deploy.mjs controller mainnet --check ADDRESS --verify`, which sends nothing to
Hedera, and anyone can repeat the comparison with `node deploy/verify.mjs mainnet`.

### Renewal

Hedera gives every token and contract an expiry date and means to charge rent to extend it, 90 days at a time. It
does not collect that rent today. When it does, an entity whose rent is not paid expires and, after a grace period,
is removed.

| | |
| --- | --- |
| Token and controller expire | 1 April 2027, 90 days after creation, and then every 90 days |
| Who pays for the token | its auto-renew account, which is the controller, `0.0.11004723`. HashScan shows it on the token's page as "Auto Renew Account" |
| Who pays for the controller | the controller itself, from its own HBAR; a contract needs no auto-renew account for that, and this one names none |
| Auto-renew period of both | 90 days (7,776,000 seconds) |
| What the controller holds | 97 HBAR, sent on 1 January 2027 |
| What that covers | about 20 years by estimate: 2.6 US cents per 90 days for each of the two, at 4.38 cents for 1 HBAR |

The auto-renew account is set when the token is created: the controller names itself. Hedera asks the auto-renew
account to agree to the creation, and the controller does, being the contract that creates the token. It cannot spend
its HBAR on anything else: only `recoverHbar` takes HBAR out. Only the token's admin key, while there is one, can name
another auto-renew account; once that key is removed, the controller pays for good.

Nothing has to be done on an expiry date: the network extends both by 90 days and takes the rent from the
controller, or takes nothing while rent is not collected. The date shown stays as it is until then.

The 20 years are an estimate and not a term that is paid for. Rent is priced in dollars, so the HBAR it takes moves
with the exchange rate, and Hedera has published a price for a contract only, none for a token. So:

- run `node deploy/verify.mjs mainnet` once or twice a year; it shows how many years the balance covers and warns
  below five;
- top up with `node deploy/renewal.mjs mainnet --broadcast`, or with a plain HBAR transfer to `0.0.11004723` from
  any wallet. An EVM call with HBAR is refused, because the controller has no `receive` function;
- look again whenever Hedera changes its rules on rent.

The HBAR can be taken out again only with `recoverHbar`, by the controller's recovery role, which the administrator
holds. [Running it](#running-it) has the details.

### Liquidity pool

XFN trades against HBAR on [SaucerSwap](https://www.saucerswap.finance), the largest exchange on Hedera, since
1 January 2027.

| | |
| --- | --- |
| Pool | [XFN / HBAR on SaucerSwap](https://www.saucerswap.finance/pool/0.0.11004758), version 1 |
| Pool contract | [`0.0.11004758`](https://hashscan.io/mainnet/contract/0.0.11004758), `0xe835928b5fa2076af8e9e272d0857679a2eed57b` |
| Pair | XFN, token `0.0.11004724`, and HBAR, which the pool holds as Wrapped HBAR, token `0.0.1456986` |
| Pool token | [`0.0.11004759`](https://hashscan.io/mainnet/token/0.0.11004759), `ssLP-WHBAR-XFN`, 8 decimals |
| Fee | 0.3% of each trade |
| Opened by | the deployer's account, `0.0.11004648`, in transaction [`0.0.11004648@1798838406.515303401`](https://hashscan.io/mainnet/transactionsById/0.0.11004648-1798838406-515303401) |
| First deposit | 10,000 XFN and 20,004.58 HBAR, for which the deployer's account received 1,414.3754846 pool tokens |

The pool belongs to SaucerSwap's contracts, not to the ones in this folder: the controller has no part in it and
cannot stop, change or drain it. Anyone can trade in it or add to it, at the price the pool has at that moment, and
whoever adds receives pool tokens that withdraw their share. What it holds and its price change with every trade, so
only the first deposit is written here; the pool's page shows the rest. XFN in the pool counts as circulating.

The pool tokens of the first deposit are in the deployer's account, so the key of `deploy/.env` can withdraw that
liquidity. Move them with the rest of the governance; see the roles above.

## The token

| Property | Value |
| --- | --- |
| Name, symbol, decimals | `FortisNet Token`, `XFN`, 6 |
| Supply | Finite, at most 2,000,000,000 XFN, enforced by the network |
| KYC, freeze, wipe, pause, fee-schedule, metadata keys | None. HTS never lets a missing key be added later |
| Supply key | The controller contract, as a `contractId` key |
| Admin key | The deployer's key at first, then a multisig, then none. Once removed it can never be set again |
| HTS treasury account | The controller contract |
| Transfer fee | None, and never: without a fee-schedule key nobody can add one. A transfer costs the network's own fee in HBAR and nothing else |
| Description and logo | [HIP-405](https://hips.hedera.com/hip/hip-405): the token's memo and its metadata field both link to `https://token.fortisnet.io/hedera` |

Nobody can pause or freeze the token, take a holder's balance, or charge a fee on its transfers: not the
controller's administrator, and not the admin key either, because those keys do not exist and cannot be added. The
supply key works only while the controller's own code runs. The controller is not upgradeable.

### The token's admin key

A Hedera token can have an admin key, and XFN is created with one: the key of the account that deploys it. It is not
a role in the controller. It is a key on the token itself, and it is stronger than the controller.

| | |
| --- | --- |
| What it is for | Setting the token's metadata field, which a contract cannot do, and repairing the token if the controller proved faulty: moving the supply key and the treasury to a new controller |
| What its holder can do | Rename or delete the token, change its memo and metadata field, move its treasury, replace the supply key and so mint without the controller, and name another account to pay for renewal |
| What it can never do | Raise the cap of 2,000,000,000 XFN, or add a freeze, wipe, pause, KYC or fee-schedule key |
| Who holds it | The key of `deploy/.env` at deployment; then a multisig; in the end nobody |

So while the admin key exists, every rule of the controller holds only as long as the holders of that key leave the
token alone. That is the price of being able to repair it. It is paid down in two steps, both with
[`deploy/token-admin.mjs`](deploy/token-admin.mjs):

```sh
node deploy/token-admin.mjs status mainnet      # the admin key and the metadata field, as they are
node deploy/token-admin.mjs handover mainnet --keys KEY,KEY,KEY --threshold 2 --broadcast
node deploy/token-admin.mjs remove mainnet --broadcast
XFN_SIGNER_KEY=... node deploy/token-admin.mjs sign mainnet 0.0.SCHEDULE --payer 0.0.ACCOUNT
```

1. **To a multisig, soon.** `handover` moves the key to a threshold of Hedera keys, such as 2 of 3 people. Hedera
   has this built in; it needs no contract. Do it before a liquidity pool is opened or a bridge is appointed: until
   then one key on one machine could mint up to the cap.
2. **Removed, in the end.** `remove` takes the admin key off the token. Nobody can change the token afterwards, and
   no admin key can ever be set again. Do it once the controller has run long enough, and been reviewed well enough,
   that nobody expects to replace it.

Both need several people, so they are made as a scheduled transaction: it waits on the network, for up to a week, and
runs by itself once enough keys have signed. A handover needs the key that holds the token now and enough of the new
keys to meet their threshold, so nobody becomes an admin without agreeing. A removal needs the keys that hold the
token now. Each signer runs `sign` with their own key, or sends a ScheduleSign for that schedule with another tool.

`node deploy/verify.mjs mainnet` shows the admin key and warns while it is a single key. Add `--token-admin KEY` (as
`status` prints it) or `--token-admin none` to have it fail when the key is not the one you expect.

**Repairing with it.** Should the controller prove faulty, the admin key moves the token's treasury and supply key
to a new contract, and the token keeps its ID, its holders and their balances. The test on a real Hedera node does
this with a stand-in contract ([`test/helpers/TakeoverProbe.sol`](test/helpers/TakeoverProbe.sol)). It is not a
matter of one transaction, and no replacement controller exists yet:

1. Hedera wants the new treasury to sign. A contract made by an EVM transaction has no key and cannot, whoever calls
   it. So the new contract is created natively (`ContractCreateTransaction`) with a key of its own.
2. The new contract associates itself with the token.
3. One `TokenUpdateTransaction` names it as treasury and as supply key, signed by the token's admin key and by the
   contract's key. Neither is enough alone. The old controller can no longer mint or burn from then on.
4. The contract's key is taken off it (`ContractUpdateTransaction` with an empty key list). Until then that key could
   change or delete the new contract; afterwards nobody can.

What a real replacement has to bring besides: the old controller's rules, and a look into the old controller's
records before every bridge mint (`getBridgeMintRecords` and `bridgeMintTransferIdsBySourceBurn` stay readable), or a
burn that was minted before could be minted again. A bridge names its controller for good, so a new controller also
means a new bridge, appointed as in [Replacing the bridge](#replacing-the-bridge).

A token that should have no admin key from the start is deployed with `--token-admin-key none`. Its metadata field
then stays empty for good and only the memo carries the link.

**Metadata.** Hedera keeps no hash of the metadata file, only the link. What the file says is therefore only as
lasting as the website: `metadata/hedera.json` and `metadata/xfn-token.svg` are what is published, and
`node deploy/metadata.mjs --live` checks that the website serves exactly them. Beside the description, the logos
and the website, the file names FortisNet's X handle and Telegram link under `properties`, which exchanges such as
SaucerSwap show with the token. It also carries `name`, `image` and `type`, which belong to the schema for NFTs
([HIP-412](https://hips.hedera.com/hip/hip-412)): HashScan checks every token's metadata against that one, and shows
a note and no logo without them. The link is in two places. The memo
carries it from the token's creation, as HIP-405 first described. The `metadata` field
([HIP-646](https://hips.hedera.com/hip/hip-646)) is where wallets, explorers and exchanges look today; a contract
cannot set it ([HIP-1028](https://hips.hedera.com/hip/hip-1028) is deferred), so the deployer sets it with the admin
key right after the token is created. Once the admin key is removed, neither can change.

## Differences from the EVM token

Governance follows the EVM token: two-day proposals, a per-mint limit, a chain registry, a bridge pause, replay
protection and a 2% ceiling on the bridge fee. These parts differ, most of them because HTS works differently:

| EVM token | On Hedera |
| --- | --- |
| One contract | Two addresses: the token (`controller.token()`) and the controller |
| Genesis minted in the constructor | `mintGenesis()`, once, after the administrator has associated with the token |
| `burn(amount)` | Approve the controller on the token, then call `controller.burn(amount)` |
| `burnFrom` | Not available |
| `burnForBridge` burns the bridge's balance | The same, but the bridge must first approve the controller |
| `permit` | Not available: HTS tokens have no EIP-2612. Use an HTS allowance |
| A transfer fee of up to 2%, and `FEE_EXEMPT_ROLE` | No transfer fee and no such role. Only the fee treasury is exempt from the bridge fee |
| The bridge fee is set at once | Lowered at once with `setBridgeFee`; raised with `proposeBridgeFee` and two days' notice, as on Algorand |
| Same address on every chain | A Hedera-specific address |

**Association.** A Hedera account must be associated with a token, or have a free automatic association
slot, before it can receive it. Minting to an EVM address that has never been used creates its account.
`checkDelivery(recipient, amount)` tells whether a mint would succeed now: `22` means yes, and any other value
is the Hedera response code it would fail with, such as `184` for an account that is not associated. Call it
with `eth_call`.

**Bridge fee.** It is zero by default and at most 2%, taken from what a bridge mints and sent to the fee treasury,
which is set with `setTreasury`. Raising it takes a proposal and two days. The fee is taken when a transfer is
minted, not when it set out, so the two days are notice and not a promise: before `activateBridgeFee`, have the
relayers mint what is registered.

**Fee treasury.** It must stay associated with the token. If it does not, bridge mints that owe a fee revert, and
nothing else is affected: holders' transfers never depend on it. Bridge mints resume when the treasury associates
again or the administrator changes the treasury or lowers the fee to zero.

## Build and test

```sh
forge test             # unit, fuzz and invariant tests
./integration/run.sh   # starts a Hedera node in Docker, tests against it, removes it
npm ci --ignore-scripts && forge build
node --test deploy/*.test.mjs   # the deployment scripts, against Anvil
```

| Tests | What they show |
| --- | --- |
| `test/FortisNetTokenController.t.sol` | The controller's rules one by one: the token's keys, genesis, roles, proposals, bridge mints and burns, the fee, recovery |
| `test/InterledgerBridgeHedera.t.sol` | The bridge against the unmodified EVM bridge and token: both directions, refunds, what registration refuses, validators, replacement |
| `test/HubPairing.t.sol` | The bridge against the unmodified hub: both directions, a genesis supply the hub was not told of, replacement under the hub |
| `test/Coverage.t.sol` | Maintenance and the rare paths. With it, every line, branch and function of both contracts is run |
| `test/Combinations.t.sol` | Every caller against every guarded function, every proposal in every state, every condition of a bridge mint, every fault in a transfer or certificate, and transfers mixed with maintenance in random order |
| `integration/live.mjs` | The assumptions of the mock, on a real node: the token as the network reports it, that it has no back door, genesis, transfers, a holder's burn, bridge mints and burns, the bridge and its replacement, recovery, the admin key's handover and removal, and a repair |
| `deploy/deploy.test.mjs` | The deployment, verify, renewal, admin-key and wallet scripts, with whole deployments on Anvil, and that both contracts fit under the size limit |

`forge coverage --no-match-coverage "test/|lib/|evm/"` measures the coverage. The unit tests cannot show how Hedera
itself behaves, since they run against a mock; whatever depends on the network is in the live test.

The live test shortens `CONFIG_DELAY` to ten seconds in a temporary copy, because a real node's clock cannot
be moved. Nothing else is changed. GitHub runs all three on every push and pull request.

## Deploy

The genesis supply is 10,000,000 XFN. It is fixed at deployment and adds to what is issued on the other chains. Use
`--genesis 0` instead if supply should arrive only through a bridge.

`node deploy/wallet.mjs` makes the account that pays and writes it to `deploy/.env`, which only you can read and which
is not part of the repository: its private key, which a wallet such as HashPack or MetaMask imports, and the 24 words
it comes from. It shows the address; send HBAR to it, which creates its account on Hedera. It never overwrites a
`.env` that is there. `node deploy/wallet.mjs --account` asks the network whether the account exists and shows both of
its names, the `0x` address and the account ID; an account that HBAR has just made has no key on record until it
sends its first transaction, which is in order.

```sh
npm ci --ignore-scripts
node deploy/wallet.mjs
node deploy/wallet.mjs --account mainnet                # has the account been made yet? its 0x address, its
                                                        # Hedera account ID (0.0.…) and the HBAR it holds
node deploy/deploy.mjs controller testnet               # check everything and show the plan; sends nothing
node deploy/deploy.mjs controller testnet --broadcast   # deploy, check, associate, mint the genesis supply and
                                                        # set the token's metadata field
node deploy/verify.mjs testnet                          # afterwards, by anyone: reads only and needs no key
node deploy/renewal.mjs testnet --broadcast             # give the controller HBAR for 20 years of renewals
node deploy/token-admin.mjs handover testnet --keys KEY,KEY,KEY --threshold 2 --broadcast   # admin key to a multisig
```

[`deploy/deploy.mjs`](deploy/deploy.mjs) needs Node.js 22+ and Foundry. Before sending, it checks the network, the
administrator's Hedera account and the metadata files, shows the highest possible cost and whether the account can pay
it, and refuses a second deployment to the same network unless given `--replace`. Afterwards it reads back the code,
the token's keys, cap, memo and treasury, the roles and the fee, and fails if any differs from what was intended. The
result is recorded in `deploy/deployments.json`, which should be committed.

**Who pays and who administers.** The account of `deploy/.env` pays. Without `--admin` it is also the administrator
and receives the genesis supply, and then the script associates it with the token and mints at once. `--admin ADDRESS`
names another, which must already have a Hedera account and be given by that account's own EVM address; it then
associates with the token and calls `mintGenesis()` itself. The administrator can be a single key or a contract such
as a `TimelockController` run by a multisig; one that starts as a single key hands over with
`beginDefaultAdminTransfer` and, two days later, `acceptDefaultAdminTransfer`. With `--account NAME` or
`--keystore FILE`, Foundry signs with an encrypted keystore instead of the `.env` key.

**The token's admin key at deployment.** It is the deployer's own key: the network refuses a token whose admin key
did not sign its creation. The account of `deploy/.env` gives its key by itself, and the script then sets the token's
metadata field with it. With a keystore the script never sees the key, so name it with `--token-admin-key` (the
deployer's compressed public key) and set the metadata field afterwards with the tool that holds the key, or pass
`--token-admin-key none`. Then move the key to a multisig; see [The token's admin key](#the-tokens-admin-key).

**Metadata.** The token's memo and metadata field link to `metadata/hedera.json` on token.fortisnet.io, and the link
is permanent once the admin key is removed. So the file and the logo have to be online before the token exists: a
mainnet deployment checks that the website serves exactly the files in `metadata/`, to any website, and stops if it
does not. `node deploy/metadata.mjs --live` runs the same check.

- For mainnet, use `mainnet`. The sources must be committed, and you confirm in the terminal.
- If the connection drops while sending, look up the deployer on [HashScan](https://hashscan.io). If a contract was
  created, run the command with `--check <address>` in place of `--broadcast` to check and record it.
- `--verify` publishes the source on Sourcify, which HashScan reads.
- `--genesis <XFN>` changes the genesis supply, in whole XFN.
- `HEDERA_RPC_URL` and `HEDERA_MIRROR_URL` replace the public endpoints.

Then give `BRIDGE_MINTER_PAUSE_ROLE` to an emergency account and revoke it from the administrator.

Do not deploy with the SDK's `ContractCreateTransaction` and an admin key: that key could delete the controller, and
with it all minting and burning. The one case that needs such a key is a [repair](#the-tokens-admin-key), and there it
is removed in the last step.

## Running it

**What the administrator can and cannot do.** This is the controller's administrator, not the holder of the
[token's admin key](#the-tokens-admin-key), which is a separate key with its own handover. It cannot mint, take or
freeze XFN, nor change the token or the contracts. It decides which bridge may mint. What adds to what a bridge can
do waits two days; what only takes away works at once; and a few settings that mint nothing are immediate too:

| Action | When it takes effect |
| --- | --- |
| Appoint a bridge, register a chain, raise the mint limit, raise the bridge fee | Two days after the proposal, within a week, by anyone's call |
| Hand the administration over | Accepted by the new administrator, two days after it was begun |
| Pause bridge mints, remove the bridge, lower the mint limit, lower the bridge fee, cancel a proposal | At once |
| Unpause bridge mints | At once, by the administrator only |
| Grant or revoke the pause role and the recovery role | At once |
| Set the fee treasury | At once |
| Recover HBAR or tokens sent to the controller by mistake | At once, by the recovery role |

The roles, all on the controller:

| Role | Can | Held by |
| --- | --- | --- |
| `DEFAULT_ADMIN_ROLE`, the administrator | Everything in the table above, and granting or revoking the pause and recovery roles | One account; handed over in two steps |
| `BRIDGE_MINTER_PAUSE_ROLE` | Pause bridge mints and cancel proposals. Cannot unpause | The administrator at first; meant for an emergency account |
| `RECOVERY_ROLE` | Take out HBAR and tokens the controller holds | The administrator at first |
| `BRIDGE_MINTER_ROLE` | `mintForBridge` and `burnForBridge` | The one appointed bridge. Granted and revoked only through the bridge-minter proposal and `clearBridgeMinter` |

The last three rows of the first table are immediate by design. The pause role can only stop mints and cancel proposals. The fee treasury only
decides where a fee already in force is paid. The recovery role cannot touch XFN in anyone's account, but it can take
out all HBAR the controller holds, which is what pays for renewals: give it to nobody but the governance.

**After a handover.** The administrator that leaves loses its pause and recovery roles, and the new one is given
neither: nothing is granted that it did not ask for. So a handover is finished only when this has been gone through,
and `node deploy/verify.mjs mainnet --admin <new administrator>` shows the first line:

| What | Should be |
| --- | --- |
| Administrator | The intended multisig or timelock, and no handover still begun |
| Pause role | Granted to the emergency account; the old administrator holds it no longer |
| Recovery role | Granted to the governance account; without a holder, nothing can be recovered |
| Bridge | The approved bridge, or none |
| Fee treasury | The intended account, associated with the token |
| Proposals | None waiting: the handover voided the old administrator's, so make them again if still wanted |
| Controller HBAR | Still there, and enough by the estimate |
| Old administrator | Holds no role |
| Token's admin key | Not touched by this handover: it moves on its own, with `token-admin.mjs handover` |

**Transfers on their way.** The bridge accepts no new transfer that could not be minted now: `registerTransfer`
refuses it while the bridge is paused or removed, above the limit for one mint, or for a recipient that cannot
receive XFN, and the sender is refunded on the other chain. A transfer that was registered before is different. Once
it is burned on the other chain it cannot be refunded there, and it is minted here only when the cause is undone:
the pause, the removal, a limit below its amount, or a fee treasury that cannot receive XFN. So after pausing,
removing a bridge or lowering the limit, look for transfers that were already registered, and undo the cause for
them or tell their senders.

**Renewal.** Hedera means to charge rent for keeping a token and a contract, every 90 days, and the token names the
controller as the account that pays. Only the token's admin key, while there is one, can name another. The controller
holds no HBAR after deployment. Hedera
does not collect this rent today, and the network's rule for an unpaid one is that the token or contract expires and,
after a grace period, is removed. So the controller is given HBAR ahead of time:

```sh
node deploy/renewal.mjs mainnet               # what it holds, and what 20 years need
node deploy/renewal.mjs mainnet --broadcast   # send the difference from the account of deploy/.env
```

The script counts 2.6 US cents every 90 days for the contract, which is Hedera's published price, and the same for
the token, for which Hedera has published none. That is about 21 cents a year, and 20 years are about 100 HBAR at
4.4 cents for 1 HBAR. Rent is priced in dollars, so the HBAR it takes moves with the exchange rate: the script
reads today's rate and sends only what is missing, and `--years` plans for another span. `verify.mjs` shows how many
years the balance pays for and warns below five. Anyone can add HBAR with a native transfer; an EVM call with HBAR is
refused, because the controller has no `receive` function. `recoverHbar` lets the recovery role take the HBAR out
again, so keep that role with the administrator.

The years are an estimate and a reserve, not a term that is paid for. Hedera may set another price for a token,
charge for a contract's storage as well, or treat a contract that is a token's treasury differently when it starts
collecting. Look at the figure again whenever Hedera changes its rules on rent, and top up then.

**Checking it, on any day.** `node deploy/verify.mjs mainnet` needs no key. It checks the controller's code, the
token's name, cap, memo and fees, its keys other than the admin key, who the genesis supply went to, and that no more
XFN exists than the cap. It shows, without judging them, the token's admin key, the administrator, the bridge, the
pause, the fee, the supply, the renewal reserve and the expiry dates the network reports. `--admin ADDRESS`,
`--bridge ADDRESS` (or `--bridge none`) and `--token-admin KEY` (or `--token-admin none`) make it fail if those are
not the ones you expect, and `--json` prints the same for a monitor.

**The single key at the start.** Until the handovers, the key in `deploy/.env` is the whole of the governance, twice:
it administers the controller and it is the token's admin key. These are two handovers. Make both to a multisig
soon, and before a liquidity pool is opened or a bridge is appointed.

## The bridge

`InterledgerBridgeHedera` moves XFN between Hedera and one paired chain. Nothing is held in reserve: XFN is burned
where it leaves and minted where it arrives. It speaks version 1 of the [protocol](../protocol/README.md), as the EVM
bridge does; [`bridge.md`](../evm/docs/bridge.md) describes a transfer in full. In short:

| Step | Where | Call | Needs |
| --- | --- | --- | --- |
| 1 | Source | `lockForBridge` | The sender's XFN, a hashlock and two deadlines |
| 2 | Destination | `registerTransfer` | Group A: the lock is final |
| 3 | Source | `markProcessing` | Group A: the registration is final |
| 4 | Source | `burnTransfer` | The sender's secret and group B |
| 5 | Destination | `mintFromBurn` | Both groups: the burn is final. No deadline |

Until step 3 the sender is refunded after `refundAfter` (`refundDeposit`); between steps 3 and 4 after `burnBefore`
(`cancelProcessing`). After the burn there is no refund, only the mint. Anyone may relay any step.

**Who can do what.** The bridge has an administrator of its own, with the same two-step handover as the controller's.

| Action | Who | When |
| --- | --- | --- |
| Pair with the other bridge and token (`setCounterpart`) | Administrator | Once, for good |
| Change the validators (`proposeValidators`, `activateValidators`) | Administrator proposes, anyone activates | Two days later, within a week |
| Cancel a proposed change of validators | Administrator or `GUARDIAN_ROLE` | At once |
| Take out XFN sent to the bridge by mistake (`recoverExcess`) | Administrator | At once; never what is locked for a transfer |
| Take out HBAR (`recoverHbar`) | Administrator | At once; the bridge needs none |

The bridge has no pause and no way to reach locked XFN. It is stopped at the controller: `pauseBridge` stops its
mints, and `clearBridgeMinter` its mints and burns; in both cases it registers nothing new, and what is locked is
refunded at its deadline. New validators void unused certificates, never a transfer. `GUARDIAN_ROLE` starts with the
administrator and is meant for an emergency account.

**What differs from the EVM bridge.** The protocol is the same; these differ because XFN on Hedera is an HTS token:

| EVM bridge | On Hedera |
| --- | --- |
| Built on the token | Built on the controller; the token's address is the one in transfers and pairings |
| Holds the token without a step | Associates itself with the token when deployed |
| Burns its own balance | Approves the controller for the exact amount, which burns it in the same call |
| Registers any well-formed transfer | Refuses at registration what could not be minted now; see [Connect a bridge](#connect-a-bridge) |

## Connect a bridge

A bridge serves one counterpart chain, and the controller has one bridge minter, so Hedera has one bridge to one
chain. To reach every other chain, that one chain is the hub's: see [Connecting to the hub](#connecting-to-the-hub).
The example here uses Ethereum (chain ID 1). The two sides use the same protocol, and the EVM side is the unmodified
`InterledgerBridge`.

1. On the controller, call `proposeChain(1, 1)`: the chain ID, then type `1` for EVM. On the EVM token, call
   `proposeChain(295, 1)` for Hedera. After two days, call `activateChain` with the same chain ID on each.
2. Deploy the Hedera bridge. The script takes the controller from `deployments.json` and proves that it controls
   the token first. Without `--broadcast` it only shows the plan:

   ```sh
   node deploy/deploy.mjs bridge testnet --remote-chain 11155111 \
     --validators-a <A1>,<A2>,<A3> --quorum-a 2 --validators-b <B1>,<B2>,<B3> --quorum-b 2 \
     --broadcast --verify
   ```

   The quorums are the signatures needed from each group. For mainnet, use `mainnet` and `--remote-chain 1`.
3. Deploy `InterledgerBridge` on the other chain with Hedera's chain ID, `295`.
4. Call `setCounterpart(bridge, token)` once on each bridge. It cannot be changed afterwards. Addresses are
   left-padded to 32 bytes. For Hedera, pass `controller.token()` as the token, not the controller.
5. Call `proposeBridgeMinter` with the bridge's address on the controller and on the EVM token. After two days,
   call `activateBridgeMinter` on each. This can run at the same time as step 1.

For testnet, use its chain ID, `296`, and a testnet on the other side.

**What Hedera refuses before the burn.** `registerTransfer` is the last step before anything is burned on the source
chain, so it checks that the transfer could be minted now. It reverts, and the deposit stays refundable, with
`MintingClosed()` while bridge mints are paused or this bridge is not the controller's bridge minter, with
`InvalidAmount()` above the limit for one mint, and with `RecipientCannotReceive(recipient, code)` if the recipient
cannot be paid. `controller.mintableBy(bridge)` shows the first two: the most that bridge could mint in one call now.

**Recipients on Hedera.** A recipient must be given as the account's own EVM address. For an account with an ECDSA
alias, that is the alias and not the long-zero form of its account ID.

**Rule for validators.** For a burn made on Hedera, `transactionReference` is the 32-byte `transactionHash` that
JSON-RPC returns, and `index` is the `logIndex` of the same log. Never use the native 48-byte transaction hash.
Two references for one burn would defeat the check that each burn is minted once.

### Connecting to the hub

[`InterledgerHub`](../evm/docs/hub.md) is one contract on one EVM chain with a route to every other chain. Paired with
it, Hedera reaches them all: XFN for Cardano goes from Hedera to the hub, and from the hub to Cardano. To the Hedera
bridge the hub is a bridge like any other, so the steps above hold, with these differences:

- `--remote-chain` is the hub's chain, and `setCounterpart` on Hedera takes the hub and the XFN token there.
- On the hub there is no bridge to deploy and no `setCounterpart`. Its administrator opens a route with `proposeRoute`
  and, two days later, `activateRoute`: the Hedera bridge, `controller.token()`, both groups of validators, a daily limit.
- **Declare Hedera's genesis supply in that route, once**, as `limits.addedSupply`: 10,000,000 XFN unless
  `--genesis` said otherwise. The hub lets a chain send back only what it knows to be there. Left at zero, none of
  the genesis supply can leave Hedera: the hub refuses such a transfer before anything is burned. `proposeLimits`
  declares it later.
- The hub limits what arrives from Hedera within a day. The Hedera side has a limit for one mint and no daily one.

[`test/HubPairing.t.sol`](test/HubPairing.t.sol) runs the Hedera bridge against the unmodified hub: both directions, an
undeclared genesis supply, and the replacement below.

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
- What is locked in the old bridge can no longer be burned. It is refunded in full after its deadline.
- A bridge inherits from one bridge only. Let everything on its way to the old bridge arrive before replacing a
  bridge a second time.

**Under the hub** the other side needs no new bridge. Deploy the new Hedera bridge with `--predecessor` (the old
Hedera bridge) and `--predecessor-counterpart` (the hub), pair it with the same hub, and open a new route to it on
the hub with `limits.addedSupply` zero, since the chain's supply is known already. Activate the route and the bridge
minter close together. From then on the hub takes no new transfer from the old bridge, what is locked there is
refunded, what the hub burned for the old bridge is minted with `mintInherited`, and the hub's account of Hedera
carries over.

## Known limits

- These contracts have had an internal review, Slither, and tests on a local Hedera node. They have not had an
  independent audit or a testnet run. Do both before mainnet.
- A repair with the admin key has been shown to be possible on a local node, with a stand-in contract. The controller
  that would replace this one has not been written.
- The limit for one bridge mint is not a limit over time, as on every other chain. `pauseBridge` is the control for
  a bridge that misbehaves.
- The metadata file is not anchored on the ledger: the token holds its link, not its hash.
- While the token has an admin key, its holders can rename or delete it and mint without the controller, up to the
  cap. See [The token's admin key](#the-tokens-admin-key) for how that ends.
- That wallets and exchanges take the name and logo from the token's metadata field is their own documentation's
  word, SaucerSwap's among them; it has not been tried with this token. Try it on testnet, and ask SaucerSwap whether
  an `https` link is accepted there, before mainnet.
- Scheduled transactions that wait for a week were tried on a local Hedera node. If a network allows only the
  default of half an hour, the signers have to sign within that time.
