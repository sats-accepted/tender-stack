---
name: deploy-tender-stack
description: "Deploy a Lightning service provider host, or a zero-sats backend for ldk-node wallets, with tender-stack init and NixOS. Use when asked to set up, deploy or scaffold such a host from tender-stack."
---

# Deploy a Lightning service provider host

`tender-stack init` writes a deployment repository built around one file, `tender-stack.toml`.
A NixOS flake turns that file into services. Run `tender-stack init` with:

```sh
nix run github:sats-accepted/tender-stack -- init <args>
```

`tender-stack init --help` lists every flag. Wherever this guide says `tender-stack init`, use
the command above. A deployed host has `tender-stack` installed.

## Before you start

Ask the person all of these questions before you run anything. Do not guess
an answer.

1. Profile:
   - `wallet-backend`: a zero-sats server for self-custodial `ldk-node`
     wallets (Esplora, VSS, RGS). It does not run a Lightning node and does
     not hold sats or hot keys. Tell them this, so they do not expect channels
     from it.
   - `private-node`: an unannounced Lightning node.
   - `routing-node`: an announced Lightning node.
   - `full-lsp`: the wallet backend and a node that sells channels over
     LSPS2.
2. Network: `mainnet`, `mutinynet`, `testnet4`, `signet` or `regtest`.
   `mainnet` is available for `wallet-backend` only.
3. The directory of the new deployment repository.
4. `routing-node`: the alias. `full-lsp`: the alias and the LSPS2 fee terms
   (`--lsps2-preset default`, or each `--lsps2-*` term).
5. RGS peers (`--rgs-peer <pubkey@host:port>`), if they want RGS on `signet`
   or `regtest`.
6. For node profiles, the peers to open channels to, if any. For each peer,
   ask for the node id and address and the capacity. Optionally ask whether to
   announce the channel and what the peer's minimum channel size is. Opening
   channels spends the node's on-chain funds.
7. Backups and optional add-ons:
   - Backups (required on `mainnet` for `wallet-backend` to protect client VSS
     state; optional on test networks): a directory on another disk
     (`--backup-posix`), or S3 (`--backup-s3-*` with bucket, endpoint, region,
     path prefix, and the host paths of the access key, secret key and
     encryption passphrase files). Pass `--acknowledge-no-backup` on `mainnet`
     only for disposable test setups after explicit confirmation.
   - TLS proxy: the domain names, and an ACME email (with a DNS provider for
     DNS-01) or certificate and key paths.
   - Metrics (`--metrics`): node_exporter on loopback. To push them, a
     Prometheus remote write URL (`--metrics-remote-write-url`), the host
     path of its bearer token file (`--metrics-bearer-token-file`) and any
     labels (`--metrics-label key=value`). The pushed series include
     balances and channel counts. The URL and labels are world-readable.

## Safety rules

- Never put a secret in `tender-stack.toml`: the file is copied to the world-readable
  Nix store. Secret keys and flags take the path of a file outside `/nix/store`
  that exists on the target host. Never ask for, print or repeat a secret
  value.
- Never restore an old snapshot or copy of `/var/lib/ldk-server-<network>`.
  Stale channel state can lose the funds in the channels.

Stop and warn the person, and wait for an explicit yes, before any of these:

- `--acknowledge-no-backup` (`backup.acknowledge_no_backup = true`) on `mainnet`.
  Losing a mainnet VSS database loses every client's encrypted Lightning state.
  Use only for disposable test setups.
- A `full-lsp` with no alias. Channels it opens stay unannounced permanently,
  because BOLT #2 fixes `announce_channel` when a channel opens.
- Switching between `full-lsp` and `private-node` or `routing-node` on the
  same network in either direction. Cross-flavour switches are unsupported
  and refused at runtime by `ldk-server-<network>-state-guard` once stamped
  or on fork WAL/`utxo-split` state (deploy the guard under the current
  profile first on pre-marker upstream nodes; `specs/ldk-server-fork.md`).
  Pass `--allow-fork-downgrade` only for a fresh host, or after exporting
  the seed, closing all channels, confirming no pending closure balances
  remain, sweeping on-chain funds, stopping `ldk-server`, and moving
  `/var/lib/ldk-server-<network>` aside.
- `inbound_splice_min_depth = 0`. The client cannot fee-bump its own splices.
- `bitcoind.p2p.listen = true` without `bind`. Bitcoin Core then listens on
  every network interface.
- `tender-stack bootstrap --retry-peer` while the open is unresolved (`open_timed_out`
  or `open_outcome_unknown`). The first open may still fund, and you would then
  have a second channel as well.
- `tender-stack bootstrap --reopen-peer`. It spends funds on a new channel to a peer
  whose channel closed.
- `tender-stack utxo-pool` without `--inspect` or `--dry-run`. By default it signs,
  broadcasts, and spends on-chain fees for an internal UTXO self-split within
  `[wallet.utxo_split]` caps (`[utxo_pool].dry_run` applies to the scheduled timer only).

## Peers

Node profiles can declare channels in `tender-stack.toml`. `tender-stack bootstrap` opens them
one at a time:

```toml
[[peers]]
uri = "<pubkey>@<host>:<port>"
capacity_sats = 1000000
# announce = true            # default: whether the node has an alias
# min_channel_sats = 400000  # the peer's minimum, checked at build time
```

The matching `tender-stack init` flag, which you can repeat, is
`--peer <uri>,<capacity_sats>[,announce=<bool>][,min=<sats>]`.

## Workflow

1. Write the repository, passing every answer as a flag:

   ```sh
   tender-stack init --non-interactive --json <dir> \
     --profile <profile> --network <network> ...
   ```

   Stdout is one JSON object. On `"ok": false`, fix what `errors` names and
   run the command again. On success, relay `warnings` to the person, note
   `secret_paths` and follow `next_steps`. Add `--force` to replace an existing `tender-stack.toml`.

2. Check it:

   ```sh
   cd <dir> && nix flake check
   ```

3. Run it in one of two ways.
   - Local VM: `nix develop -c just vm`. No port is forwarded and SSH is off.
     The VM needs a terminal, and Ctrl-a x quits it.
   - Real host: copy the machine's `hardware-configuration.nix` into the
     repository and `git add` it, set the bootloader and SSH access in
     `host.nix`, create every file in `secret_paths` on the host, then run on
     the host, as root, once the person agrees:

     ```sh
     nixos-rebuild switch --flake .#node
     ```

4. Verify on the host:

   ```sh
   tender-stack status --json --check
   sudo tender-stack status --ready
   tender-stack status --pairing
   ```

   `--check` exits 1 if a unit or timer is unhealthy (a passing check does not
   mean that a service has finished syncing). `--ready` (run as root so service
   probes can be read) exits 1 if any unit or timer is unhealthy, a probe fails,
   or `bitcoind`, Esplora, RGS, or LDK Server is still syncing or missing a
   fresh snapshot (add `--json` for structured `ready` and `not_ready` fields).
   Exit 1 is expected during initial sync while `bitcoind` completes IBD,
   Esplora indexes, or RGS builds its first snapshot; wait and re-run until it
   prints `readiness: ready`. `--ready` verifies unit health, probes, and sync
   against a local `bitcoind`, not channels, liquidity, or tip lag against a
   remote `bitcoind`. `--pairing` prints copy-pasteable
   client endpoints (Esplora, VSS, unpruned `RGS_URL` at `/snapshot/v2` for
   full-RAM clients, bounded `RGS_PRUNED_URL` at `/snapshot/v2/pruned` for
   memory-bounded clients when RGS pruning is enabled, and LSP peer) for an
   `ldk-node` wallet client; moving a client with a persisted `NetworkGraph`
   between `RGS_URL` and `RGS_PRUNED_URL` requires resetting its persisted
   graph and RGS sync timestamp to `0`. If `lsps2.require_token_file` is
   configured, it also notes that clients must supply the LSPS2 token out of
   band (never printing the secret).
   On `full-lsp`, `tender-stack utxo-pool --inspect` reads confirmed funding
   coins without mutating the wallet, `tender-stack utxo-pool --dry-run`
   previews an internal UTXO self-split without broadcasting, and bare
   `tender-stack utxo-pool` signs, broadcasts, and spends on-chain fees.

5. Run `tender-stack bootstrap` on the host, as root, until it reports ready:

   ```sh
   tender-stack bootstrap --once --json
   ```

   The exit codes are 0 for ready, 10 for paused, 1 for a runtime, lock or
   state error, and 2 for a bad command line. `pause.reason` says why it
   stopped, and `next_steps` says what to do. `--watch --json` repeats while
   blocks, a deposit or a peer can clear the pause, and prints one JSON line
   per change. It is safe to run again because it never repeats a channel open
   by itself. It opens a declared peer's channel as soon as the wallet can
   fund every unopened one.

   It pauses for the person in these cases:
   - `seed_backup_required`: every profile except `wallet-backend` runs a node
     with a seed. Have the person back up the seed off the machine, as root,
     encrypted:

     ```sh
     set -o pipefail
     ldk-server-export-seed-<network> | age -r <recipient> > seed.age
     ```

     Then have them check that the backup decrypts to 24 words. Run
     `--confirm-seed-backup` only after they say it does. `[backup]` does not
     cover the seed.
   - `awaiting_funds`: relay `deposit_address` and `shortfall_sats`. The
     person sends the funds.
   - A peer that rejected, failed, timed out or closed: relay the reason.
     After the cause is fixed, run `--retry-peer <pubkey>`, or
     `--reopen-peer <pubkey>` for a closed channel.
   - `blocked_below_peer_min`: raise the peer's `capacity_sats` and rebuild.

   A ready result does not show that an LSPS2 open works or that the node can
   receive. `unverified` lists what was not checked.
