# tender-stack

NixOS infrastructure for a Lightning service provider, on mutinynet first
and mainnet later. This flake packages each upstream service and exports it
as a NixOS module. A host imports the module and sets its options, so a
desktop and a dedicated host run the same configuration.

| Service | Upstream | Module | Spec | Caller |
| ------- | -------- | ------ | ---- | ------ |
| VSS | [lightningdevkit/vss-server](https://github.com/lightningdevkit/vss-server), from [our fork's branch `wallet-lease`](https://github.com/amackillop/vss-server/tree/wallet-lease) with store leases, write fencing and HTTP/TCP keep-alive | `nixosModules.vss-server` | [architecture](specs/architecture.md) | ldk-node clients |
| bitcoind | [bitcoin/bitcoin](https://github.com/bitcoin/bitcoin), with [a signet block-time patch](https://github.com/amackillop/bitcoin/commit/98946bed9e20b860f89aef39133563d1d863bfc4) for mutinynet | `nixosModules.bitcoind` | [architecture](specs/architecture.md) | local and remote chain clients |
| Fulcrum | [cculianu/Fulcrum](https://github.com/cculianu/Fulcrum) | `nixosModules.fulcrum` | [architecture](specs/architecture.md) | Electrum clients on the LAN |
| RGS | [lightningdevkit/rapid-gossip-sync-server](https://github.com/lightningdevkit/rapid-gossip-sync-server), from [our fork's branch `lsp`](https://github.com/amackillop/rapid-gossip-sync-server/tree/lsp) with [a v2 reference-timestamp fix](https://github.com/amackillop/rapid-gossip-sync-server/commit/5e9bf584934f6396fb1a7f8ef7b02603e8a3fe9e), [a cached-graph restart fix](https://github.com/amackillop/rapid-gossip-sync-server/commit/79588567ef50b50bbe69a6e6480f857fd47685e5), [dual unpruned/pruned v2 endpoints with rename-aside swap recovery](https://github.com/amackillop/rapid-gossip-sync-server/commit/997269e1a858f8f7ab7776ff977ed2e0ab812086), [configurable interval/granularity, optional v1 suppression, and bounded symlinks](https://github.com/amackillop/rapid-gossip-sync-server/commit/e0152f7efe7459f399200035d4ff1b0ec3f17691), and [optional UTXO spentness checking for pruned snapshots](https://github.com/amackillop/rapid-gossip-sync-server/commit/9fbacc122c33f764f1bb82bc4bf71853fd700b69) | `nixosModules.rgs` | [architecture](specs/architecture.md) | ldk-node clients whose chain source cannot verify gossip |
| LSP node | [lightningdevkit/ldk-server](https://github.com/lightningdevkit/ldk-server) (default); with `lsps2.enable = true`, [our fork's tag `tender-lsp-6-coins-2`](https://github.com/amackillop/ldk-server/tree/tender-lsp-6-coins-2) with LSPS2 splice-in and funding-coin pools | `nixosModules.ldk-server` | [ldk-server-fork](specs/ldk-server-fork.md) | ldk-node clients using LSPS2 |
| Esplora | [Blockstream/electrs](https://github.com/Blockstream/electrs), new-index | `nixosModules.esplora` | [architecture](specs/architecture.md) | Esplora clients on the LAN (ldk-node) |
| Regtest network | the modules above, on regtest | `nixosModules.regtest` | [architecture](specs/architecture.md) | a client's end-to-end tests |
| Proxy | `nginx` + `security.acme` (nixpkgs) | `nixosModules.proxy` | [architecture](specs/architecture.md) | TLS clients reaching VSS, Esplora, or RGS |
| VPS ingress relay | `haproxy` + `wireguard-tools` (nixpkgs) | `nixosModules.relay` | [architecture](specs/architecture.md) | external HTTPS and Lightning P2P clients reaching a tunnelled origin |
| Origin relay client | `wireguard-tools` + `nftables` (nixpkgs) | `nixosModules.relay-client` | [architecture](specs/architecture.md) | origins behind NAT or CGNAT connecting outbound to `nixosModules.relay` |
| Host hardening | `dbus-broker` policy (nixpkgs) | `nixosModules.security` | [architecture](specs/architecture.md) | hosts running the services |
| Profiles | the modules above | `nixosModules.profiles` | [architecture](specs/architecture.md) | hosts running the services |
| Status | `tender-stack status`, which reads systemd and the services | `nixosModules.status` | [deployment-and-bootstrap](specs/deployment-and-bootstrap.md) | operators and monitors |
| Metrics | `node_exporter` and `vmagent` (nixpkgs) | `nixosModules.metrics` | [architecture](specs/architecture.md) | a Prometheus server or remote write endpoint |
| Deployment | one typed `tender-stack.toml` that configures the profiles and services | `nixosModules.deployment` | [deployment-and-bootstrap](specs/deployment-and-bootstrap.md) | operators describing a host without Nix options |
| Bootstrap | `tender-stack bootstrap`, which uses `tender-stack status`, bitcoind and LDK Server | `nixosModules.deployment` | [deployment-and-bootstrap](specs/deployment-and-bootstrap.md) | operators bringing a booted host to ready |

## Profiles

A profile enables the services for one kind of host, all on loopback
([specs/architecture.md](specs/architecture.md)):

| Profile | Services |
| ------- | -------- |
| `privateNode` | bitcoind and an unannounced Lightning node without LSPS2 |
| `routingNode` | bitcoind and a Lightning node with an `alias` and without LSPS2 |
| `walletBackend` | bitcoind, Esplora, VSS and, where it has public peers, RGS |
| `fullLsp` | `walletBackend` and the LSP node serving LSPS2 |

`walletBackend` is a zero-sats server for self-custodial hardware and
mobile `ldk-node` wallets. It provides:

- your own Esplora
- VSS, which stores what the wallet encrypts
- RGS where available: on by default on mainnet and mutinynet (serving unpruned
  snapshots at `/snapshot/v2` and a pruned stream bounded at 26,000 channels
  and 6,500 nodes at `/snapshot/v2/pruned` for memory-bounded clients),
  optional with named peers on signet and regtest, and absent on testnet4

It has no hot keys, so pair it with manual channels or any LSPS2 LSP.

`privateNode`, `routingNode` and `fullLsp` each configure the node for their
network, so enable only one of them per network. You can add `hardenedHost`
to any profile to harden the host.

```nix
services.tender-stack.profiles = {
  hardenedHost.enable = true;
  # Or fullLsp, which adds the LSP's node and takes its LSPS2 fee terms.
  walletBackend = {
    enable = true;
    network = "mutinynet";
    backupDir = "/mnt/backup";
  };
};
```

## Before you start

Decide these before you run `tender-stack init`:

- Profile. `wallet-backend` does not run a Lightning node and does not hold
  sats or hot keys.
- Network. `mainnet` is `wallet-backend` only.
- The directory of the deployment repository.
- For `routing-node`, the node's alias. For `full-lsp`, the alias and the
  LSPS2 fee terms.
- RGS peers, if you want RGS on `signet` or `regtest`.
- Channel peers, if any, on a node profile: the node id, address and
  capacity of each.
- Backups (required on `mainnet` for `wallet-backend` to protect client VSS
  state; optional on test networks): a directory on another disk, or S3
  (bucket, endpoint, region, path prefix, and the host paths of the access
  key, secret key and encryption passphrase files).
- TLS proxy, if any: the domain names, and either an ACME email (with a
  DNS provider for DNS-01) or certificate and key paths.

These can wait:

- `hardware-configuration.nix` (`git add` it), and the bootloader and SSH
  key in `host.nix`.
- `announcement_addresses`, with the network's P2P port: 39735
  (mutinynet), 49735 (testnet4), 59735 (signet) or 19735 (regtest).
- `firewall_interfaces`, DNS records and port forwarding.
- The secret files themselves, placed on the host.
- Performance and log tuning.
- Funding, channels, and a copy of the node's seed
  (`ldk-server-export-seed-<network>`): see [Bootstrap](#bootstrap).

These are hard or unsafe to change after the first start on a real host:

- `network`: each network has its own state, and funds stay on the old
  network.
- Switching between `full-lsp` and `private-node` or `routing-node` on the
  same network in either direction is unsupported and refused at runtime by
  `ldk-server-<network>-state-guard` once stamped or on fork WAL/`utxo-split`
  state (deploy the guard under the current profile first on pre-marker
  upstream nodes; [specs/ldk-server-fork.md](specs/ldk-server-fork.md)). To
  change profile on an existing node, export the seed, close all channels,
  confirm no pending closure balances remain, sweep on-chain funds, stop the
  service, and move `/var/lib/ldk-server-<network>` aside.
- A blank `full-lsp` alias: channels opened without an alias stay
  unannounced permanently.
- Backup encryption and path prefix: changing either starts a new backup
  repository.
- Never restore an old copy of `/var/lib/ldk-server-<network>`: you can
  lose the funds in your channels. `[backup]` does not cover that directory.

## Deployment template

`nixosModules.deployment` reads a host's profile, network and a few other
choices from `tender-stack.toml` ([specs/deployment-and-bootstrap.md](specs/deployment-and-bootstrap.md)). The template is
a deployment repository built around that file, with a local VM. `tender-stack init`
asks for the choices and writes the repository:

```sh
nix run github:sats-accepted/tender-stack -- init my-node
```

`tender-stack init --help` lists the flags that skip the questions. AI agents: run
`tender-stack skill` for the agent deployment workflow (`nix run
github:sats-accepted/tender-stack -- skill`). To write `tender-stack.toml`
by hand, start from the bare template:

```sh
nix flake init -t github:sats-accepted/tender-stack
git init && git add -A
```

Then follow the [template README](templates/default/README.md).

## Status

The four service profiles install `tender-stack`. Its `status` subcommand reports
on the host ([specs/deployment-and-bootstrap.md](specs/deployment-and-bootstrap.md)):

```sh
tender-stack status              # a table of units, checks and a few facts from each service
tender-stack status --json       # the same as JSON (includes healthy, ready, and not_ready)
tender-stack status --pairing    # copy-pasteable client endpoints (add --json for JSON)
tender-stack status --check      # exit 1 if a unit or timer is unhealthy (ignores sync readiness)
sudo tender-stack status --ready # exit 1 if any unit is unhealthy, a probe fails, or a service is still syncing
tender-stack status --prometheus # the same as Prometheus metrics
tender-stack utxo-pool --inspect # inspect confirmed LSPS2 funding coins without splitting
tender-stack utxo-pool --dry-run # preview an internal UTXO self-split without broadcasting
tender-stack utxo-pool           # run one internal UTXO self-split (signs, broadcasts, and spends fees)
```

Without `--inspect` or `--dry-run`, `tender-stack utxo-pool` signs, broadcasts,
and spends on-chain fees for an internal self-split within the server's
`[wallet.utxo_split]` caps. `utxoPool.dryRun` (`[utxo_pool].dry_run`) applies
to the scheduled timer only.

`--check` tests whether units and timers are healthy, not whether a service
has synced; an Esplora that is still indexing passes. Use `--ready` (run as
root so service probes can be read) to require unit health plus sync and
snapshot readiness across enabled services.

A check is marked `dependency_failed_trigger` if its timer fired while a
dependency was unavailable, such as a missing backup disk. The mark stays
until the service next completes. After you fix the cause, run
`systemctl start <service>` to clear it.

## Metrics

With a `[metrics]` table in `tender-stack.toml`, node_exporter serves the host's
metrics and the `tender-stack status --prometheus` output on `127.0.0.1:9100`. If you
set `remote_write_url`, vmagent also pushes them ([specs/architecture.md](specs/architecture.md)):

```toml
[metrics]
remote_write_url = "https://metrics.example.com/api/v1/write"
remote_write_bearer_token_file = "/run/secrets/metrics-token"

[metrics.external_labels]
environment = "staging"
```

`tender-stack init --metrics` writes the table, and the `--metrics-*` flags set its
keys.

## Bootstrap

A host deployed from `tender-stack.toml` has `tender-stack bootstrap`
([specs/deployment-and-bootstrap.md](specs/deployment-and-bootstrap.md)). Run it as root. It takes the host through
chain sync, the seed backup, funding and opening channels to the declared
peers, and pauses when you need to act. Declare peers in `tender-stack.toml`:

```toml
[[peers]]
uri = "<pubkey>@<host>:<port>"
capacity_sats = 1000000
# announce = true            # default: whether the node has an alias
# min_channel_sats = 400000  # the peer's minimum, checked at build time
```

```sh
tender-stack bootstrap                        # one pass (--once, the default)
tender-stack bootstrap --watch --json         # repeat while waiting clears the pause
tender-stack bootstrap --confirm-seed-backup  # after the seed is backed up off the host
tender-stack bootstrap --retry-peer <pubkey>  # open again after a failed or unresolved open
tender-stack bootstrap --reopen-peer <pubkey> # open again after the channel closed
```

The exit codes are:

- 0: ready
- 10: paused
- 1: runtime, lock or state error
- 2: bad command line

It pauses for you to back up the seed and to send funds, and it never repeats
a channel open by itself. An open that timed out or has an unknown outcome
may still fund. If you use `--retry-peer` then, you can end up with a second
channel. On `wallet-backend`, it only waits for the chain to sync.

## Flake outputs

- `nixosModules.default` imports all the modules without enabling any
  service. Every exported module has a deduplicating `key`, so you can import
  `nixosModules.default` alongside individual `nixosModules.*`.
- `overlays.default` adds `pkgs.tender-stack` with the eight service packages
  (`bitcoind`, `bitcoind-mutinynet`, `blockstream-electrs`, `fulcrum`,
  `ldk-server`, `ldk-server-upstream`, `rapid-gossip-sync-server`, and
  `vss-server`) and the `tender-stack` command, without shadowing `pkgs.bitcoind` or
  `pkgs.fulcrum`. Put `overlays.default` before any overlay that references
  `final.tender-stack.*`. If an overlay replaces `pkgs.bitcoind` with
  `final.tender-stack.bitcoind-mutinynet`, do not set
  `services.tender-stack.useVersionLockedPkgs = false`: `mkPackages` would then receive
  the already-patched `pkgs.bitcoind`.
- `packages.<system>.tender-stack`, also the default package, is the `tender-stack` command:
  `init`, `bootstrap`, `status`, `utxo-pool` and `skill`
  ([specs/deployment-and-bootstrap.md](specs/deployment-and-bootstrap.md)).
- `services.tender-stack.reservedPorts.enable` defaults to `true`, reserving
  every enabled service's unprivileged (`>= 1024`) listening ports in
  `boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports"` via `mkDefault`.
  Hosts that previously configured `net.ipv4.ip_local_reserved_ports` by hand
  replace the whole generated list; remove the manual sysctl or move any extra
  ports into `services.tender-stack.reservedPorts.extraPorts`.
- `services.tender-stack.useVersionLockedPkgs` defaults to `true`, which makes this
  flake's pinned `packages.<system>` each module's default `package`. Set it
  to `false` to build the default service packages from the host's `pkgs`.
  Two things do not change with this option:
  - `blockstream-electrs` always comes from this flake's `electrs` input, so
    the crate and its linked RocksDB stay matched.
  - Runtime helpers (`postgresql_18`, `nginx`, `pgbackrest`, `coreutils`,
    `openssl`, `iproute2`, `util-linux`, `jq`, and regtest's `bitcoind`,
    `socat`, and `curl`) always come from the host's `pkgs`.
- Flake outputs target `x86_64-linux` and `aarch64-linux`. On
  `x86_64-linux`, `just check` evaluates `aarch64-linux` derivations for
  the eight service packages without building or VM-testing them on
  `aarch64-linux`.

## CVE scan

```sh
just cve-scan                      # flags go to vulnix
just cve-scan -w whitelist.toml    # skip advisories already triaged
```

The recipe builds `nixosConfigurations.cve-scan`, a representative LSP host
on mutinynet ([nix/cve-scan.nix](nix/cve-scan.nix)), and runs
`vulnix --closure` on the result. vulnix matches the names and versions of
the derivations in the runtime closure, such as glibc, OpenSSL, nginx,
PostgreSQL and pgBackRest, against NVD. `just check` only evaluates that host.

A clean result has gaps:
- The Linux kernel is not checked: vulnix 1.12.5 reads only NVD's
  application entries, and NVD files the kernel as an operating system.
- Rust crates compiled into `tools`, `electrs`, `ldk-server`, RGS and
  `vss-server` are not checked by `vulnix`; run `just cargo-audit` (flags
  forward to `cargo audit`, and `just check` verifies offline via
  `cargo-audit-eval` that all six `Cargo.lock` files exist and parse without
  auditing advisories).
- Names match literally, so a package whose name differs from its NVD
  product, such as `bitcoind-mutinynet`, matches nothing. The reverse also
  happens: vulnix reports an unrelated product with the same name.
- Store paths without a local deriver are skipped; `-vv` lists them.

The recipe exits 2 when an advisory is not whitelisted. vulnix also exits
2 on some of its own errors, so read the report.

## A regtest network for end-to-end tests

`nixosModules.regtest` runs these modules as one regtest network: bitcoind
with a wallet, Esplora, the LSP with the LSPS2 schedule from
[specs/ldk-server-fork.md](specs/ldk-server-fork.md), a payer node,
RGS and VSS ([specs/architecture.md](specs/architecture.md)). On a Linux host with Nix, you
can run the network in a local VM without root. The VM uses KVM if you can
open `/dev/kvm`:

```sh
just regtest-up                    # from another repository: nix run <this flake>#regtest-vm -- up
. ~/.local/state/tender-stack-regtest/env   # or $XDG_STATE_HOME/tender-stack-regtest/env: endpoints, node ids, credentials
just regtest-down
```

`up` starts on a new disk and returns once every service responds. The flags
are:

- `--client-bind IPV4`: by default every port is forwarded on 127.0.0.1 only.
  This flag binds the four client ports (`esplora`, `lsp_p2p`, `rgs`, `vss`)
  to that interface address and keeps the five admin ports on 127.0.0.1. It
  refuses `0.0.0.0`.
- `--offset N`: moves all ports by N, for when a port is taken.
  `nix run .#regtest-vm -- ports` lists them.
- `--keep`: reuses the last disk.

To run a second copy, give it `--offset N` and its own `--dir DIR`. Pass both
to its `down` and `ssh` too.

A client's tests drive the network from the host:
- Mine and fund through bitcoind's RPC as `$REGTEST_BITCOIND_RPC_USER`:
  run `createwallet` and `getnewaddress`, then `generatetoaddress` 101 blocks
  to that address so the first coinbase matures. Then `sendtoaddress` to a
  node's address and mine a block to confirm it. After an `up --keep`, run
  `loadwallet` to load the wallet again.
- Call the LSP and the payer at `$REGTEST_LSP_GRPC` and `$REGTEST_PAYER_GRPC`
  with the certificate and macaroon the env file names, as
  `ldk-server-cli -b "$REGTEST_LSP_GRPC" -t "$REGTEST_LSP_TLS_CERT" -m "$(cat "$REGTEST_LSP_MACAROON")"`.
- Point the client's own nodes at `$REGTEST_LSP_P2P`, `$REGTEST_ESPLORA_URL`,
  `$REGTEST_RGS_URL` and `$REGTEST_VSS_URL`.
- Run a command in the guest with `nix run .#regtest-vm -- ssh -- <command>`,
  for example `systemctl restart rgs-regtest` to get a snapshot that includes
  the channels announced since RGS last started.

To work on this repository, read [AGENTS.md](AGENTS.md).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT), at your option.
