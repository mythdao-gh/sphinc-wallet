# sphinc-wallet panel

Deployment panel for the SLH-DSA smart wallet stack (master plan §6.3 T-3.3):
Svelte 5 + m3-svelte + ethers, consuming @mythdao/deploy-kit.

- Deploys the `WalletProvider` beacon with an explicit owner (Safe-capable) —
  byte-identical to `forge build` output injected by `scripts/build-bytecode.mjs`.
- Creates one deterministic wallet per 32-byte SLH-DSA-SHA2-128s pubkey
  (CREATE2 salted by the pubkey through the beacon's `construct`).

## Run

```
node node_modules/vite/bin/vite.js
```

`node_modules/` is vendored by copy (see deploy-kit/README.md). Ownership
configuration uses the same URL params as the other panels
(?safefactory=&safesingleton=&safefallback= for Anvil/private chains).
