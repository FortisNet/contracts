# WalletRegistry

**Dedicated to [FortisNet](https://fortisnet.io) wallets.** This contract backs
the FortisNet wallet app, giving each user serverless, cross-device sync of their
encrypted wallet backup and contact list.

Signature-authenticated on-chain storage for two per-user blobs — `wallets` and
`contacts`. Not an ERC-20: there is no token, only a registry keyed by `address`.

**Hybrid classical + post-quantum auth.** Anyone can submit a write (gasless-
friendly), but it applies only if it carries **two independent signatures** over
the same operation: (1) a classical **ECDSA / EIP-712** signature recovering to
`owner`, and (2) a post-quantum **hash-based signature** (Winternitz OTS "WOTS+"
over a Merkle tree) verified against the caller-supplied Merkle `pqRoot`. An
attacker must forge BOTH — so the registry is safe today (ECDSA) and stays safe
against a quantum computer (the WOTS+ half is pure keccak256; Shor can't touch
it, Grover only halves it → ~128-bit). See the contract header for the full
scheme. Replay is stopped by a per-account `nonce` (ECDSA) and a one-time Merkle
`leaf` counter (WOTS).

**No registration.** An account is the commitment to both keys —
`accountId = keccak256(owner, pqRoot)` — so there is no separate step and no
trust-on-first-use window: only the holder of the WOTS secrets for `pqRoot` can
write under that id, and a different root is simply a different account. Every
write is a single, identical call.

## Contract API

Writes bundle their auth into a `PqAuth` struct:
`PqAuth { uint256 deadline; bytes ecdsaSignature; bytes32[] wotsSignature; bytes32[] merkleProof; }`

| Function | Purpose |
| --- | --- |
| `setWallet(address owner, bytes32 pqRoot, bytes data, PqAuth auth)` | Set the account's wallet blob (ECDSA + WOTS) |
| `setContacts(address owner, bytes32 pqRoot, bytes data, PqAuth auth)` | Set the account's contacts blob (ECDSA + WOTS) |
| `clear(address owner, bytes32 pqRoot, PqAuth auth)` | Clear both blobs (ECDSA + WOTS) |
| `accountId(address owner, bytes32 pqRoot) → bytes32` | The account key `keccak256(owner, pqRoot)` |
| `getWallets / getContacts (address owner, bytes32 pqRoot) → bytes` | Read a blob |
| `getNonce(address owner, bytes32 pqRoot) → uint256` | ECDSA replay nonce to sign with |
| `getLeaf(address owner, bytes32 pqRoot) → uint256` | Next one-time WOTS leaf to spend |
| `getWalletUpdatedAt / getContactsUpdatedAt (address owner, bytes32 pqRoot) → uint256` | Unix time a blob was last written (0 if unset) |
| `getWalletCount / getContactsCount () → uint256` | Global count of stored (non-empty) blobs |
| `domainSeparatorEIP712()` | Current EIP-712 domain separator |
| `hashUpdateWalletEIP712 / hashUpdateContactsEIP712` | Exact ECDSA digest, for cross-checking |
| `walletPqMessage / contactsPqMessage / clearPqMessage` | Exact 256-bit message the WOTS signature signs |

`deadline` is a unix timestamp (seconds); the call reverts with `SignatureExpired`
once `block.timestamp` passes it, and with `DeadlineTooFar` if it is more than
**5 minutes** in the future (signatures must be short-lived). The app signs with
`deadline = now + 2 minutes`.

## EIP-712 payload

This is the **classical (ECDSA) half**; each write also needs the WOTS half
(see below). Each struct binds `pqRoot`, so an ECDSA signature is valid for
exactly one account.

```
domain = {
  name: "FortisWalletRegistry",
  version: "3",
  chainId: <chain id>,
  verifyingContract: <deployed address>,
}

// dataHash = keccak256(data)   // `data` is the raw bytes blob
UpdateWallet   = { owner: address, pqRoot: bytes32, dataHash: bytes32, nonce: uint256, deadline: uint256 }
UpdateContacts = { owner: address, pqRoot: bytes32, dataHash: bytes32, nonce: uint256, deadline: uint256 }
Clear          = { owner: address, pqRoot: bytes32, nonce: uint256, deadline: uint256 }   // no blob
```

### App backup publication

1. The synchronise password and original profile credentials derive the
   encryption key and owner key. The WOTS tree for new publications is scoped
   to the chain and contract.
2. The app previews the fee with a bounded gas limit and shows the destination
   for approval. The preview sends no backup calldata or registry proofs to the
   RPC.
3. After approval, the app reads the current nonce and leaf and gives the
   authorisation a two-minute deadline. It signs the EIP-712 update with ECDSA
   and signs the chain-specific message with the current WOTS leaf.
4. The approved transaction carries the encrypted blob, both signatures and
   the Merkle proof for that leaf. The app verifies the published
   backup by comparing the returned ciphertext with the submitted bytes.

The contract accepts the proofs from any payer. The Flutter app discloses them
when it submits the approved transaction. The synchronise password and original
profile credentials locate and decrypt the backup. Import also reads the
original unscoped synchronise-password backups.

## Post-quantum details

The post-quantum half is a **Winternitz OTS (WOTS+) over a Merkle tree**, verified
with only `keccak256`:

- **W = 16** → a 256-bit message becomes 64 base-16 digits + 3 checksum digits =
  67 hash chains; verification walks each chain to the top, hashes the tops into a
  WOTS leaf, and folds the Merkle proof to the registered root.
- **Position-tweaked chains** (`keccak256(chainIndex, step, x)`) — WOTS+ style, so
  no two hash calls share a function (defeats generic multi-target attacks).
- **One-time / stateful:** each write spends the next Merkle `leaf` (`getLeaf`);
  reuse is impossible (the counter only advances). Tree size caps total writes.
- **Cost:** ~hundreds of k gas per write for the WOTS verify (still cents on BNB)
  — vs millions + a hand-rolled SHAKE-256 for a lattice scheme like Falcon.
- **Hardening:** for maximum assurance move to full WOTS+ (random bitmasks) or
  SPHINCS+ (stateless, FIPS-205). See the contract header.

## Build and test

The registry uses [Foundry](https://getfoundry.sh/) and shares the token
project’s copy of [forge-std](../token/evm/lib/forge-std/) through the
`lib/forge-std` symlink. From the repository root, run

```sh
cd evm/wallet_registry
forge build
forge test -vv
```

The [tests](test/) cover signed updates, replay protection, cross-chain
signature handling and deterministic deployment addresses.

## Deployment — same address on every chain

[`script/DeployWalletRegistry.s.sol`](script/DeployWalletRegistry.s.sol) deploys
via **CREATE2** through the canonical deterministic-deployment factory at
`0x4e59b44847b379578588920cA78FbF26c0B4956C`, which is pre-deployed on Ethereum,
BNB Chain, and most EVM networks. The address is derived from
`keccak256(0xff, factory, salt, keccak256(creationCode))` — it has **no chainId
input**, and `WalletRegistry` has a no-arg constructor, so the **same salt yields
the identical address on ETH and BNB** (and anywhere else).

```bash
install -m 600 .env.example .env  # new installations only, configure RPC and explorer access
cast wallet import deployer --interactive  # once, unless already imported

# Recommended: dry-run first — this PRINTS the deterministic address, no broadcast.
forge script script/DeployWalletRegistry.s.sol --account deployer --rpc-url ethereum

# Deploy + verify (run the same command per chain → same address):
forge script script/DeployWalletRegistry.s.sol --account deployer --rpc-url ethereum --broadcast --verify
forge script script/DeployWalletRegistry.s.sol --account deployer --rpc-url bnb      --broadcast --verify
forge script script/DeployWalletRegistry.s.sol --account deployer --rpc-url base     --broadcast --verify
```

Notes:

- The script prints the predicted address before broadcasting and `require`s that
  the deployed address matches. It is **idempotent** — if code already exists at
  the predicted address, it skips deployment.
- The address does **not** depend on your deployer EOA — the CREATE2 factory is
  the sender — so you can use different keys per chain and still get the same
  address. You only need each deployer EOA funded for gas on its chain.
- To mint a *different* deterministic address, set `SALT` in `.env` (keep it
  identical across chains to keep the address identical).
- If a chain lacks the factory, the script reverts with a clear message; deploy
  the singleton factory there first (see the
  [foundry docs on deterministic deployment](https://book.getfoundry.sh/tutorials/create2-tutorial)).

## Notes / possible extensions

- Signatures use 65-byte `(r,s,v)`; malleable (high-`s`) and non-27/28 `v` values
  are rejected.
- `nonce` is shared across both fields, so signatures must be produced in the
  order they are submitted. Split into two nonce mappings if you need to sign
  wallet and contact updates independently in parallel.
- There is no access control beyond the signature: each address governs only its
  own entries.

### Audit notes (no exploitable issues found)

The contract was reviewed; no fund-losing or authorization-bypass bugs were
found. Things to be aware of before mainnet deployment:

- **No signature expiry.** A signed-but-unsubmitted update stays valid until the
  owner's nonce advances. If you need signatures to age out, add a `deadline`
  field to each struct and `require(block.timestamp <= deadline)`.
- **EOA-only.** Authorization uses raw `ecrecover`, so smart-contract wallets
  (EIP-1271) cannot authorize updates. Fine if FortisNet keys are EOAs; add an
  EIP-1271 fallback otherwise.
- **Signer must emit `v ∈ {27,28}`.** Signers that return `v ∈ {0,1}` must add 27
  before submitting (`eth_signTypedData_v4` already returns 27/28).
- **Data is public.** On-chain `bytes` are world-readable; encrypt the wallet and
  contact blobs client-side before storing.

## Deployed

Hybrid (ECDSA + WOTS+) contract — same CREATE2 address on all three chains:
**`0xC6A3512b95AC437b6fae0AF3E21289Dd232e6587`** (7,053 bytes, verified).
Deployer `0x297bF464Ff45324D9e9bbDb2e5C59411e5f085bC`, salt
`keccak256("fortisnet.io/WalletRegistry/v1")`.

| Chain | Explorer | Deploy tx |
| --- | --- | --- |
| Ethereum (1) | [etherscan](https://etherscan.io/address/0xc6a3512b95ac437b6fae0af3e21289dd232e6587) | `0x29aec30abfff9c9e975cc52ef55cd74f200351436d6aed0aca9a9c8e47446913` |
| BNB Chain (56) | [bscscan](https://bscscan.com/address/0xc6a3512b95ac437b6fae0af3e21289dd232e6587) | `0x6e32f1159c0cbf40e55c6486c3455cb4281e5b53b8390c99e41c0f93cf5ae5e5` |
| Base (8453) | [basescan](https://basescan.org/address/0xc6a3512b95ac437b6fae0af3e21289dd232e6587) | `0xdd3f9732e30851d3db4606ed311861838bc42b42a46a09cc85fec205fd43a289` |

An earlier non-hybrid version lived at `0xB1B88EE05f948D4c70e29BFfdF348cdbc6f54Dd5`
(ETH + BNB) — superseded by the address above.
