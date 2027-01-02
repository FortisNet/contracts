[![FortisNet](assets/fortisnet-lockup-black.svg)](https://fortisnet.io)

> *People and AI agents will work across borders, services and networks.
> They need a shared foundation for identity, resources, value and
> verifiable results. FortisNet is building toward that foundation.*

# FortisNet Cross-Chain Contracts

This repository contains FortisNet’s cross-chain smart contracts for EVM
networks, Solana, Hedera, Algorand, Stellar and Cardano, and its token on the
XRP Ledger. The token contracts manage XFN. The wallet registry lets users
restore encrypted wallet backups and contacts on another device.

![FortisNet cross-chain contracts connecting two networks](assets/social-preview.svg)

## Contracts

| Contract | What it does |
| --- | --- |
| [**Token (ERC-20)**](token/evm/src/FortisNetToken.sol) | Implements FortisNet Token (XFN) with six decimals. Tracks cross-chain burns and mints and limits supply to two billion XFN per deployment. |
| [**Hub**](token/evm/docs/hub.md) | Connects all chains: one contract on an EVM chain with a route to every other chain, so XFN can go from any of them to any other. |
| [**Token (Hedera)**](token/hedera/README.md) | Creates XFN as a native Hedera Token Service token, controls its supply under the same governance rules, and bridges it to an EVM chain. |
| [**Token (Solana)**](token/solana/README.md) | Two programs that issue XFN as an SPL token and bridge it to an EVM chain. |
| [**Token (Algorand)**](token/algorand/README.md) | Two applications that issue XFN as an Algorand Standard Asset and bridge it to an EVM chain. |
| [**Token (Stellar)**](token/stellar/README.md) | Two Soroban contracts that issue XFN as a classic Stellar asset and bridge it to an EVM chain. |
| [**Token (Cardano)**](token/cardano/README.md) | Two Plutus V3 scripts that issue XFN as a Cardano native token and bridge it to an EVM chain. |
| [**Token (XRP Ledger)**](token/xrpl/README.md) | Issues XFN as an issued token, which trades on the ledger's exchange and in its pools. Whoever signs for the issuing account controls it, because the ledger's main network runs no contracts. |
| [**WalletRegistry (EVM)**](wallet_registry/src/WalletRegistry.sol) | Stores encrypted wallet backups and contacts separately. Each update requires an EIP-712 signature and a WOTS+ signature. |

## Live deployments

XFN is live on nine networks. On the five EVM networks it has one address; on Cardano it is a native token, known by
its policy ID, which begins and ends like that address; on Algorand it is a standard asset, known by the number the
network gave it; on Hedera it is a native token, known by its token ID; on Stellar it is a classic asset, known by its
code and issuer, with an asset contract whose address begins and ends much like the EVM address.

| Network | Chain ID | Token | Explorer | Created in | Minted at creation |
| --- | --- | --- | --- | --- | --- |
| Ethereum | 1 | `0xd608fF4B43348891217Aa03AF054D85f8e1BC464` | [Etherscan](https://etherscan.io/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0x525c58de…`](https://etherscan.io/tx/0x525c58deb3b6de5322786c1c274a761838bf9d8bc4d29fde26ac4c5f29cd8446) | 100,000,000 XFN |
| Base | 8453 | `0xd608fF4B43348891217Aa03AF054D85f8e1BC464` | [Basescan](https://basescan.org/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0x8dc5519d…`](https://basescan.org/tx/0x8dc5519ded3e1dd6386efe2a650190685c93402b7f460cdbfe680539e7ac43df) | 100,000,000 XFN |
| BNB Smart Chain | 56 | `0xd608fF4B43348891217Aa03AF054D85f8e1BC464` | [BscScan](https://bscscan.com/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0xf157015a…`](https://bscscan.com/tx/0xf157015a5a59b587fc0e7b91d0145f954382dd2de020e67e0feba49e2e48bcff) | 100,000,000 XFN |
| Robinhood Chain | 4663 | `0xd608fF4B43348891217Aa03AF054D85f8e1BC464` | [Blockscout](https://robinhoodchain.blockscout.com/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0xe9e7ebd0…`](https://robinhoodchain.blockscout.com/tx/0xe9e7ebd086477b19b935c3c2cdcf2fec39be937bb140f23a9eb2ffc4216b13cb) | 100,000,000 XFN |
| Avalanche C-Chain | 43114 | `0xd608fF4B43348891217Aa03AF054D85f8e1BC464` | [Snowtrace](https://snowtrace.io/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464) | [`0xf549c057…`](https://snowtrace.io/tx/0xf549c05723bd868a606f996c1a0ca2b4fe13b85ad44a74ba1003adbb31b78eb7) | 100,000,000 XFN |
| Cardano | main network | `d608fa3a25e19719c0264becf63dc5ee4e0875b3d991a25b7bcbc464` | [Cardanoscan](https://cardanoscan.io/token/asset1k0x0nshpyw472sldvctqftm4ut5ara0004l393) | [`c82d2458…`](https://cardanoscan.io/transaction/c82d245840197bc08e5a0873c436bf53fa77e5c667a89b7d133888ce540f0c92) | 10,000,000 XFN |
| Algorand | main network | asset `3829837260` | [Lora](https://lora.algokit.io/mainnet/asset/3829837260) | [`ATXGSW3R…`](https://lora.algokit.io/mainnet/transaction/ATXGSW3R7AC3ZZQZEWVERN7WHRPP7YVVGKH7UH7XF4J65HG6HHUA) | 10,000,000 XFN |
| Hedera | 295 | token `0.0.11004724` | [HashScan](https://hashscan.io/mainnet/token/0.0.11004724) | [`0x04006792…`](https://hashscan.io/mainnet/transaction/1798833269.174412104) | 10,000,000 XFN |
| Stellar | main network | asset `XFN:GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2`, contract `CD6IPYMF6B6Z37POCRXCCMEGRU7NLBR4Q2EAZJVRTCH4QZ6OG7RBC464` | [StellarExpert](https://stellar.expert/explorer/public/asset/XFN-GA2KTJXIQ5TK4COEDHDTGZQT3YMA5KXETQSHS5EL72QN3O56FOWI74N2) | [`e3542531…`](https://stellar.expert/explorer/public/tx/e35425311a2fdce3eff4d4f3b8ea82d14e38ae0951fbc5ed54de93560982ed71) | 10,000,000 XFN |

| | EVM networks | Cardano | Algorand | Hedera | Stellar |
| --- | --- | --- | --- | --- | --- |
| Symbol and decimals | XFN, 6 | XFN, 6 | XFN, 6 | XFN, 6 | XFN, 7; bridged in 6 |
| Standard | ERC-20 | Native token with CIP-68 metadata | Algorand Standard Asset with ARC-3 metadata and ARC-62 supply | Hedera Token Service token with HIP-405 metadata | Classic Stellar asset with its asset contract (SEP-41) and SEP-1 metadata |
| Asset name | | `0014df1058464e`, fingerprint `asset1k0x0nshpyw472sldvctqftm4ut5ara0004l393` | `FortisNet Token`; controller application `3829835563` | `FortisNet Token`; controller contract `0.0.11004723`, `0x0556A88f4bEb673268B1E0C4CF3599F3C0DaFA14`, whose source is [verified](token/hedera/README.md#verified-source) | `FortisNet Token`; controller contract `CA7JRRTHJSWM2RDAEV5TTHLCC4NXVUOUUQQDU2BATMJVXLHOEPSDGBIX`, whose build is [attested](token/stellar/README.md#verified-build) |
| Largest supply | 2,000,000,000 XFN on each network | 2,000,000,000 XFN | 2,000,000,000 XFN | 2,000,000,000 XFN | 2,000,000,000 XFN |
| Administrator | `0x297bF464Ff45324D9e9bbDb2e5C59411e5f085bC` | `addr1qxc0dv8rx86hvlkvx883a473p7fg7jj8ash659c6pttrke6muh58h5c5ll24u4dqj2ffrgx936j4xn4k33rp9n2gvcjskjgl0p` | `EQ4NIOXTB2XQANMETGH27RSZBA3ZZEWAL3RAFCXBGCXYJFVN3YOLRHSDIY` | `0x7937540a60CaAd75593eF9013112a65e8f902B9A`, account `0.0.11004648`, which also holds the token's [admin key](token/hedera/README.md#the-tokens-admin-key) | `GD5VGEX4KIJ3DFVZZT3RPBP3KKOGGMOHK7BK6EOYWQ3FSXJUKDR3WHZ4` |
| Bridge | none appointed yet | none appointed yet | none appointed yet | none appointed yet | none appointed yet |
| Release | [`xfn-evm-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-evm-v1.0.0) | [`xfn-cardano-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-cardano-v1.0.0) | [`xfn-algorand-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-algorand-v1.0.0) | [`xfn-hedera-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-hedera-v1.0.0) | [`xfn-stellar-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-stellar-v1.0.0) |
| Full record | [token/evm](token/evm/README.md#mainnet-deployment), [`deployments.json`](token/evm/deploy/deployments.json) | [token/cardano](token/cardano/README.md#on-the-main-network), [`deployments.json`](token/cardano/deploy/deployments.json) | [token/algorand](token/algorand/README.md#on-the-main-network), [`deployments.json`](token/algorand/deploy/deployments.json) | [token/hedera](token/hedera/README.md#on-the-main-network), [`deployments.json`](token/hedera/deploy/deployments.json) | [token/stellar](token/stellar/README.md#on-the-main-network), [`deployments.json`](token/stellar/deploy/deployments.json) |

Each release is a tag on the source of the live token, with what anyone needs to build it again and compare it with
the network.

No bridge is appointed on any network yet, so supply can change nowhere. The tokens on Solana and the XRP Ledger are
not on their main networks.

The asset on Algorand holds the hashes of its metadata and logo for good. So `https://token.fortisnet.io/algorand` and
`https://token.fortisnet.io/assets/xfn-token.png` must never change, move or stop being served. See
[token/algorand](token/algorand/README.md#on-the-main-network).

The token on Hedera still has an admin key, held by its deployer, which is stronger than its controller: its holder
can rename or delete the token and replace the supply key. It is to move to a multisig and then be removed. See
[token/hedera](token/hedera/README.md#the-tokens-admin-key).

The asset on Stellar takes its name, description and logo from
`https://token.fortisnet.io/.well-known/stellar.toml`. Its issuer names that home domain and is locked, so the file
must stay at that address for good. See [token/stellar](token/stellar/README.md#metadata).

## Build and test

Install [Foundry](https://getfoundry.sh/) and run any of these commands from the
repository root. The projects include their test dependencies.

```sh
# Token (ERC-20)
(cd token/evm && forge build && forge test -vv)

# Token (Hedera)
(cd token/hedera && forge build && forge test -vv)

# Token (Solana): needs Rust, Node.js 22+ and the Solana CLI 4.4.2
(cd token/protocol && npm ci --ignore-scripts) && (cd token/solana && npm ci --ignore-scripts && ./build.sh && npm test)

# Token (Algorand): needs Docker and Node.js 22+
token/algorand/integration/run.sh

# Token (Stellar): needs Rust
(cd token/stellar && cargo test --locked)

# Token (Cardano): needs Aiken 1.1.24
(cd token/cardano && aiken check)

# Token (XRP Ledger): needs Node.js 22+
(cd token/protocol && npm ci --ignore-scripts) && (cd token/xrpl && npm ci --ignore-scripts && npm test)

# WalletRegistry (EVM)
(cd wallet_registry && forge build && forge test -vv)
```
