---
name: xfn-algorand-mainnet
description: What is permanent about XFN on Algorand's main network, and how to check, change or operate it safely. Use before touching anything under token/algorand, the Algorand metadata or logo on token.fortisnet.io, or any task that sends a transaction to Algorand mainnet.
---

# XFN on Algorand mainnet

XFN is live on Algorand since 31 December 2026. The asset and its controller can never be changed, so most
mistakes here cannot be undone.

## Facts

| What | Value |
| --- | --- |
| Asset | `3829837260` |
| Controller | application `3829835563`, account `HCBXCLZGUQIGC5RHWQOH5O3ZT3MBYLIDMLSP7KCOKKOZL4GXOVDNA6PHDM` |
| Administrator and pauser | `EQ4NIOXTB2XQANMETGH27RSZBA3ZZEWAL3RAFCXBGCXYJFVN3YOLRHSDIY` |
| Deployed from | release `xfn-algorand-v1.0.0` |
| Record | `deploy/deployments.json` |
| Metadata | `https://token.fortisnet.io/algorand`, SHA-256 `41c0c78840141aab28fdad0955a2861a54cfb279c535e23695af7258a9054a32` |
| Logo | `https://token.fortisnet.io/assets/xfn-token.png`, SHA-256 `7cb9c0c72353d04f23801cd2688074dd233732a9329dc4ba6382e41ae0a14138` |

## Never change these

`https://token.fortisnet.io/algorand` and `https://token.fortisnet.io/assets/xfn-token.png` must never change, move
or stop being served: the asset holds the hash of the first, and the first holds the hash of the second, for good.

- Do not edit, reformat or re-save `metadata/algorand.mainnet.json` or `metadata/xfn.png`. One changed byte, even a
  line ending or a re-compressed image, makes every wallet's integrity check fail, and nothing on chain can be
  updated to match.
- The same two files live in the `token-page` repository as `algorand` and `assets/xfn-token.png`. A new logo or a
  redesign of the token page gets a new file name. These two stay.
- Both must be served with `Access-Control-Allow-Origin: *`, and `/algorand` as `application/json`.
- If someone asks for a new description, logo or link for the Algorand asset: it cannot be done. Say so; do not
  try to approximate it by editing the files.

`node deploy/metadata.mjs --app 3829835563 --live` checks all of this against the live website.

## The contracts

- The controller on mainnet is the program in `artifacts/Controller.arc56.json` at the release tag. A change to
  `xfn/controller.py` now changes nothing on mainnet: it would only apply to a new asset on another network. Do not
  describe such a change as a fix to the live token.
- `metadata/algorand.json` is the template with `0` for the application ID and must keep matching the constants in
  `xfn/controller.py`. It is not the published file.
- After changing any contract, recompile (see "Build and test" in the README) and commit the artifacts; CI compares.

## Checking and operating

- `node deploy/verify.mjs mainnet` compares the live token with this repository. It reads only and needs no key.
  Run it before and after anything that touches mainnet.
- `deploy/.env` holds the administrator's key. Never print it, commit it or copy it anywhere.
- Every transaction to mainnet needs the owner's explicit go-ahead for that action: a handover, a proposal, a
  bridge, a fee, a pause. What is granted takes two days and can be cancelled before it activates; a registered
  chain is permanent.
- `./integration/run.sh` runs the whole test on a local node in Docker. It never touches a public network.
