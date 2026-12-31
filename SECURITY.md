# Security Policy

## Pre-mainnet status

`tender-stack` is under active development. The `wallet-backend` profile
(`bitcoind`, Esplora, VSS, and RGS) supports **mainnet**. The Lightning node
profiles (`private-node`, `routing-node`, and `full-lsp`) run `ldk-server` and
target **mutinynet**, **testnet4**, **signet**, and **regtest** only. Do
**not** run `ldk-server` on mainnet or load mainnet funds onto a node.

## Secret and state boundaries

- Never put secrets in `tender-stack.toml` or Nix expressions: both are copied
  to the world-readable Nix store. Pass paths to host secret files outside
  `/nix/store` (for example under `/run/secrets`) instead.
- Never restore an old snapshot or copy of `/var/lib/ldk-server-<network>`:
  stale Lightning channel state can result in loss of funds. `[backup]` covers
  PostgreSQL databases only and intentionally excludes Lightning node state.

## Reporting a vulnerability

Please do **not** open a public GitHub issue for security vulnerabilities.

Report security issues privately via GitHub Security Advisories on
[`sats-accepted/tender-stack`](https://github.com/sats-accepted/tender-stack/security/advisories/new).
Include:

- A clear description of the vulnerability and its impact (funds safety,
  key/secret exposure, sandbox or firewall bypass, or denial of service).
- Steps to reproduce, affected commit SHA, and host configuration.

We will acknowledge reports promptly and coordinate a fix before public
disclosure.
