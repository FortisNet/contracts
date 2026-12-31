# FortisNet Token (XFN)

[All FortisNet contracts](../README.md)

XFN is one token on several networks, with 6 decimals and at most 2,000,000,000 XFN on each. Each folder holds the
token for one network and, where there is one, its bridge. [`protocol/`](protocol/README.md) is what the bridges share.

## Where XFN is live

| Network | Token | Explorer | Code | Release |
| --- | --- | --- | --- | --- |
| Ethereum, Base, BNB Smart Chain, Robinhood Chain, Avalanche C-Chain | `0xd608fF4B43348891217Aa03AF054D85f8e1BC464` on each | [Etherscan](https://etherscan.io/token/0xd608fF4B43348891217Aa03AF054D85f8e1BC464), and the others in the [main README](../README.md#live-deployments) | [`evm/`](evm/README.md) | [`xfn-evm-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-evm-v1.0.0) |
| Cardano | policy ID `d608fa3a25e19719c0264becf63dc5ee4e0875b3d991a25b7bcbc464`, fingerprint `asset1k0x0nshpyw472sldvctqftm4ut5ara0004l393` | [Cardanoscan](https://cardanoscan.io/token/asset1k0x0nshpyw472sldvctqftm4ut5ara0004l393) | [`cardano/`](cardano/README.md) | [`xfn-cardano-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-cardano-v1.0.0) |
| Algorand | asset `3829837260`, controller application `3829835563` | [Lora](https://lora.algokit.io/mainnet/asset/3829837260) | [`algorand/`](algorand/README.md) | [`xfn-algorand-v1.0.0`](https://github.com/FortisNet/contracts/releases/tag/xfn-algorand-v1.0.0) |

On Algorand a token has no address: it is known by its asset number. The controller's account, which created the
asset and holds what is not minted, is `HCBXCLZGUQIGC5RHWQOH5O3ZT3MBYLIDMLSP7KCOKKOZL4GXOVDNA6PHDM`.

Each release is a tag on the source of the live token, with what anyone needs to build it again and compare it with
the network.

No bridge is appointed on any network yet. The [main README](../README.md#live-deployments) has the transactions,
administrators and amounts minted at creation.

## Not on a main network yet

| Network | Code |
| --- | --- |
| Hedera | [`hedera/`](hedera/README.md) |
| Solana | [`solana/`](solana/README.md) |
| Stellar | [`stellar/`](stellar/README.md) |
| XRP Ledger | [`xrpl/`](xrpl/README.md) |

## What must never change

The asset on Algorand holds the hashes of its metadata and logo for good. `https://token.fortisnet.io/algorand` and
`https://token.fortisnet.io/assets/xfn-token.png` must never change, move or stop being served. See
[`algorand/`](algorand/README.md#on-the-main-network).
