# XFN bridge protocol, version 1

[All FortisNet contracts](../../README.md)

Everything that validators, relayers and wallets hash or sign, in JavaScript, and the rules for chains outside
the EVM. [`InterledgerBridge`](../evm/src/InterledgerBridge.sol) defines the protocol; nothing here changes it.

`vectors.json` holds transfers and hashes that the EVM contract itself produced. The JavaScript here, the Stellar
contracts, the Cardano scripts and the Solana programs are all tested against that one file.

## A transfer

1. The sender locks XFN on the source chain. Group A of the validators attests it (`LOCK_FINALIZED`).
2. The transfer is registered on the destination. Group A attests it (`REGISTRY_FINALIZED`).
3. The source marks the transfer as processing. Until then the sender can be refunded after `refundAfter`.
4. With the sender's secret and group B's permission (`AUTHORIZE_BURN`), the source burns the XFN.
5. Both groups attest the burn (`BURN_FINALIZED`), and the destination mints.

If the burn does not happen by `burnBefore`, the sender is refunded, and both groups attest that
(`REFUND_FINALIZED`) to close the registration.

## Rules for every chain

- **Amounts** have 6 decimals, whatever the chain's own token uses.
- **The transfer ID** is `keccak256(abi.encode(keccak256("FNX_BRIDGE_TRANSFER_V1"), ...the 14 fields))`.
- **The nonce** is any number up to 2^256 that makes the transfer's ID unique. Some chains count, others use a hash, so
  a contract has to accept all 32 bytes.
- **The hashlock** is the SHA-256 of a random 32-byte secret.
- **Signatures** are secp256k1 signatures of an EIP-712 digest, with a low `s`. A certificate has exactly the quorum
  of each group that has to sign. Solana also takes more.
- **The EIP-712 domain** of an EVM bridge has its address as `verifyingContract`. Any other bridge has its 32-byte
  party as `salt`, so its domain type is
  `EIP712Domain(string name,string version,uint256 chainId,bytes32 salt)`.

### Chain IDs

An EVM chain uses its EIP-155 ID. The others have an ID assigned by governance: 2^32 plus the chain's
[SLIP-44](https://github.com/satoshilabs/slips/blob/master/slip-0044.md) number. Test networks add 2^40.

| Chain | Mainnet | Testnet |
| --- | --- | --- |
| Algorand | 4294967579 | 1103806595355 |
| Solana | 4294967797 | 1103806595573 |
| XRP Ledger | 4294967440 | 1103806595216 |
| Stellar | 4294967444 | 1103806595220 |
| Cardano | 4294969111 | 1103806596887 |

### Accounts

| Chain | Type | The 32 bytes |
| --- | --- | --- |
| EVM, Hedera | 1 | The 20-byte address after 12 zero bytes |
| Stellar | 2 (RAW32) | The key or contract hash inside the address, without its type |
| Cardano | 2 (RAW32) | BLAKE2b-256 of the address bytes. For the token: of its policy ID and asset name |
| Algorand | 2 (RAW32) | The public key or application hash inside the address. For the token: its asset ID as a number |
| Solana | 2 (RAW32) | The address. A recipient is a wallet, not its token account. The bridge is its own account, not the program |
| XRP Ledger | 3 (TAGGED20) | The account ID, with the destination tag if there is one. Bridge and token are both the issuer |

A Cardano party cannot be turned back into an address, so whoever registers a transfer needs the full address.

### Receipts

| Chain | `transactionReference` | `index` | `blockNumber`, `blockHash` |
| --- | --- | --- | --- |
| EVM | Transaction hash | `logIndex` in the block | Block number and hash |
| Stellar | Transaction hash | Position of the bridge's event in the transaction | Ledger number and hash |
| XRP Ledger | Transaction hash | 0 | Ledger index and hash |
| Cardano | Transaction ID | 0 | Block height and header hash |
| Algorand | Transaction ID, decoded from base32 | 0. Only calls made to the bridge directly count | Round and block hash |
| Solana | SHA-256 of the 64-byte transaction signature | Position of the bridge's instruction among all that ran, inner ones included | Slot and block hash |

Validators sign only what is final: a block the chain cannot take back. On Solana that is the commitment
`finalized`, not `confirmed`. On Cardano that takes far longer than on
the others: about 12 hours for a block that can never be undone. Choose `refundAfter` and `burnBefore` with that in mind.

## More than two chains

Each chain's token accepts one bridge, and each bridge is paired with one other chain, for good. To connect all chains,
pair each of their bridges with [the hub](../evm/docs/hub.md), a contract on one EVM chain that has a route to every
other. XFN then goes from any chain to any other by way of the hub. `hub.mjs` has what a wallet needs for that.

## Test

```sh
npm ci --ignore-scripts && npm test
forge test                       # the vectors still match the EVM contract
WRITE_VECTORS=true forge test    # write them again, after a change to the vectors' inputs
```
