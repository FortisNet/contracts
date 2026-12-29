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
| [**Token (XRP Ledger)**](token/xrpl/README.md) | Issues XFN as a Multi-Purpose Token. The bridge's validators control it, because the ledger's main network runs no contracts. |
| [**WalletRegistry (EVM)**](wallet_registry/src/WalletRegistry.sol) | Stores encrypted wallet backups and contacts separately. Each update requires an EIP-712 signature and a WOTS+ signature. |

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
