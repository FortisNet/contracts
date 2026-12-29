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
| [**Token (ERC-20)**](token/evm/src/FortisNetToken.sol) | Implements FortisNet Token (XFN) with six decimals. Tracks cross-chain burns and mints and limits supply to two billion XFN per deployment. |
| [**Token (Hedera)**](token/hedera/README.md) | Creates XFN as a native Hedera Token Service token, controls its supply under the same governance rules, and bridges it to an EVM chain. |
| [**WalletRegistry (EVM)**](wallet_registry/src/WalletRegistry.sol) | Stores encrypted wallet backups and contacts separately. Each update requires an EIP-712 signature and a WOTS+ signature. |

## Build and test

Install [Foundry](https://getfoundry.sh/) and run any of these commands from the
repository root. The projects include their test dependencies.

```sh
# Token (ERC-20)
(cd token/evm && forge build && forge test -vv)

# Token (Hedera)
(cd token/hedera && forge build && forge test -vv)

# WalletRegistry (EVM)
(cd wallet_registry && forge build && forge test -vv)
```
