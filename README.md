[![FortisNet](assets/fortisnet-lockup-black.svg)](https://fortisnet.io)

> *People and AI agents will work across borders, services and networks.
> They need a shared foundation for identity, resources, value and
> verifiable results. FortisNet is building toward that foundation.*

# FortisNet Cross-Chain Contracts

This repository contains FortisNet’s cross-chain smart contracts for EVM
networks. The token contract manages XFN. The wallet registry lets users
restore encrypted wallet backups and contacts on another device.

![FortisNet cross-chain contracts connecting two networks](assets/social-preview.svg)

## Contracts

| Contract | What it does |
| --- | --- |
| [**Token (ERC-20)**](evm/token/evm/src/FortisNetToken.sol) | Implements FortisNet Token (XFN) with six decimals. Tracks cross-chain burns and mints and limits supply to two billion XFN per deployment. |
| [**WalletRegistry (EVM)**](evm/wallet_registry/src/WalletRegistry.sol) | Stores encrypted wallet backups and contacts separately. Each update requires an EIP-712 signature and a WOTS+ signature. |

## Build and test

Install [Foundry](https://getfoundry.sh/) and run either command from the
repository root. Both projects include their test dependencies.

```sh
# Token (ERC-20)
(cd evm/token/evm && forge build && forge test -vv)

# WalletRegistry (EVM)
(cd evm/wallet_registry && forge build && forge test -vv)
```
