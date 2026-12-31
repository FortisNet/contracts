# Agent instructions for XFN on Algorand

XFN is live on Algorand's main network as asset `3829837260`, and neither the asset nor its controller can be changed.

Read the [mainnet skill](.agents/skills/xfn-algorand-mainnet/SKILL.md) before changing anything in this folder,
before touching the Algorand metadata or logo on token.fortisnet.io, and before any task that sends a transaction to
Algorand mainnet.

The rule that matters most: `https://token.fortisnet.io/algorand` and `https://token.fortisnet.io/assets/xfn-token.png`
must never change, move or stop being served. The asset holds their hashes for good. That includes
`metadata/algorand.mainnet.json` and `metadata/xfn.png` here, and `algorand` and `assets/xfn-token.png` in the
`token-page` repository.
