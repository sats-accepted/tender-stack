---
name: deploy-lsp
description: "Deploy a Lightning service provider host, or a zero-sats backend for ldk-node wallets, with lsp-init and NixOS. Use when asked to set up, deploy or scaffold such a host from lightning-service-provider."
---

# Deploy a Lightning service provider host

`lsp-init` writes a deployment repository around one file, `lsp.toml`, which
a NixOS flake turns into services. Run it with:

```sh
nix run github:amackillop/lightning-service-provider#lsp-init -- <args>
```

`--help` lists every flag. Every command below that says `lsp-init` means the
line above.

## Before you start

Ask the person all of this before running anything. Do not guess an answer.

1. Profile:
   - `wallet-backend`: a zero-sats server for self-custodial `ldk-node`
     wallets (Esplora, VSS, RGS). It runs no Lightning node and holds no
     sats or hot keys. Say so, so they do not expect channels from it.
   - `private-node`: an unannounced Lightning node.
   - `routing-node`: an announced Lightning node.
   - `full-lsp`: the wallet backend and a node selling channels over LSPS2.
2. Network: `mainnet`, `mutinynet`, `testnet4`, `signet` or `regtest`.
   `mainnet` is offered for `wallet-backend` only.
3. The directory of the new deployment repository.
4. `routing-node`: the alias. `full-lsp`: the alias and the LSPS2 fee terms
   (`--lsps2-preset default`, or each `--lsps2-*` term).
5. RGS peers (`--rgs-peer <pubkey@host:port>`), if they want RGS on `signet`
   or `regtest`.
6. Optional add-ons:
   - Backups: a directory on another disk, or S3 (bucket, endpoint, region,
     path prefix, and the host paths of the access key, secret key and
     encryption passphrase files).
   - TLS proxy: the domain names, and an ACME email (with a DNS provider for
     DNS-01) or certificate and key paths.

## Safety rules

- Never put a secret in `lsp.toml`: the Nix store makes it world-readable.
  Secret keys and flags take the path of a file outside `/nix/store` that
  exists on the target host. Never ask for, print or repeat a secret value.
- Never restore an old snapshot or copy of `/var/lib/ldk-server-<network>`.
  Stale channel state can lose the channels' funds.

Stop and warn the person, and wait for an explicit yes, before any of these:

- A `full-lsp` with no alias. Channels it opens are unannounced for good:
  BOLT #2 fixes `announce_channel` when a channel opens.
- Moving `full-lsp` to `private-node` or `routing-node` on the same network.
  It runs upstream's node over our fork's state, which is untested and unsafe
  (spec 05). Pass `--allow-fork-downgrade` only after they accept that.
- `inbound_splice_min_depth = 0`. The client cannot fee-bump its own splices.
- `bitcoind.p2p.listen = true` without `bind`. Bitcoin Core then listens on
  every interface.

## Workflow

1. Write the repository, naming every answer as a flag:

   ```sh
   lsp-init --non-interactive --json <dir> \
     --profile <profile> --network <network> ...
   ```

   Stdout is one JSON object. On `"ok": false`, fix what `errors` names and
   run again. On success, relay `warnings`, note `secret_paths` and follow
   `next_steps`. Add `--force` to replace an existing `lsp.toml`.

2. Check it:

   ```sh
   cd <dir> && nix flake check
   ```

3. Run it one of two ways.
   - Local VM: `nix develop -c just vm`. No port is forwarded and SSH is off.
     Ctrl-a x quits, and it needs a terminal.
   - Real host: copy the machine's `hardware-configuration.nix` into the
     repository and `git add` it, set the bootloader and SSH access in
     `host.nix`, create every file in `secret_paths` on the host, then run on
     the host, as root, once the person agrees:

     ```sh
     nixos-rebuild switch --flake .#node
     ```

4. Verify on the host:

   ```sh
   lsp-status --json --check
   ```

   It exits 1 if a unit or timer is unhealthy. It does not show that a
   service has finished syncing.

5. Every profile but `wallet-backend` runs a node with a seed. Have the
   person back it up off the machine, as root, encrypted:

   ```sh
   set -o pipefail
   ldk-server-export-seed-<network> | age -r <recipient> > seed.age
   ```

   Then have them check that it decrypts to 24 words. `[backup]` does not
   cover the seed.
