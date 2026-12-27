# lightning-service-provider

A Lightning service provider's infrastructure, on mutinynet first and
mainnet later. Each service is an upstream program that this flake
packages and exports as a NixOS module. A host imports the module and
sets its options, so a desktop and a dedicated host run the same
configuration.

| Service | Upstream | Module | Spec | Caller |
| ------- | -------- | ------ | ---- | ------ |
| VSS | [lightningdevkit/vss-server](https://github.com/lightningdevkit/vss-server) | `nixosModules.vss-server` | [01](specs/01-vss.md) | ldk-node clients |
| bitcoind | [bitcoin/bitcoin](https://github.com/bitcoin/bitcoin), with [a signet block-time patch](https://github.com/amackillop/bitcoin/commit/98946bed9e20b860f89aef39133563d1d863bfc4) for mutinynet | `nixosModules.bitcoind` | [02](specs/02-bitcoind.md) | local and remote chain clients |
| Fulcrum | [cculianu/Fulcrum](https://github.com/cculianu/Fulcrum) | `nixosModules.fulcrum` | [03](specs/03-fulcrum.md) | Electrum clients on the LAN |
| RGS | [lightningdevkit/rapid-gossip-sync-server](https://github.com/lightningdevkit/rapid-gossip-sync-server), from [our fork's branch `lsp`](https://github.com/amackillop/rapid-gossip-sync-server/tree/lsp) with [a v2 reference-timestamp fix](https://github.com/amackillop/rapid-gossip-sync-server/commit/5e9bf584934f6396fb1a7f8ef7b02603e8a3fe9e) and [a cached-graph restart fix](https://github.com/amackillop/rapid-gossip-sync-server/commit/79588567ef50b50bbe69a6e6480f857fd47685e5) | `nixosModules.rgs` | [04](specs/04-rgs.md) | ldk-node clients whose chain source cannot verify gossip |
| LSP node | [lightningdevkit/ldk-server](https://github.com/lightningdevkit/ldk-server) (default); with `lsps2.enable = true`, [our fork's tag `tender-lsp-5`](https://github.com/amackillop/ldk-server/tree/tender-lsp-5) with LSPS2 splice-in | `nixosModules.ldk-server` | [05](specs/05-ldk-server.md) | ldk-node clients using LSPS2 |
| Esplora | [Blockstream/electrs](https://github.com/Blockstream/electrs), new-index | `nixosModules.esplora` | [06](specs/06-esplora.md) | Esplora clients on the LAN (ldk-node) |
| Regtest network | the modules above, on regtest | `nixosModules.regtest` | [07](specs/07-regtest.md) | a client's end-to-end tests |
| Proxy | `nginx` + `security.acme` (nixpkgs) | `nixosModules.proxy` | [08](specs/08-proxy.md) | TLS clients reaching VSS, Esplora, or RGS |
| Host hardening | `dbus-broker` policy (nixpkgs) | `nixosModules.security` | [09](specs/09-profiles.md) | hosts running the services |
| Profiles | the modules above | `nixosModules.profiles` | [09](specs/09-profiles.md) | hosts running the services |
| Status | `lsp status` over systemd and the services | `nixosModules.status` | [10](specs/10-status.md) | operators and monitors |
| Metrics | `node_exporter` and `vmagent` (nixpkgs) | `nixosModules.metrics` | [13](specs/13-metrics.md) | a Prometheus server or remote write endpoint |
| Deployment | one typed `lsp.toml` over the profiles and services | `nixosModules.deployment` | [11](specs/11-deployment.md) | operators describing a host without Nix options |
| Bootstrap | `lsp bootstrap` over `lsp status`, bitcoind and LDK Server | `nixosModules.deployment` | [12](specs/12-bootstrap.md) | operators taking a booted host to ready |

## Profiles

A profile turns on the services one kind of host needs, all on loopback
([spec 09](specs/09-profiles.md)):

| Profile | Services |
| ------- | -------- |
| `privateNode` | bitcoind and an unannounced Lightning node without LSPS2 |
| `routingNode` | bitcoind and a Lightning node with an `alias` and without LSPS2 |
| `walletBackend` | bitcoind, Esplora, VSS and, where it has public peers, RGS |
| `fullLsp` | `walletBackend` and the LSP node serving LSPS2 |

`walletBackend` is a zero-sats server for self-custodial hardware and
mobile `ldk-node` wallets: your own Esplora, VSS holding what the wallet
encrypts, and RGS where available (on by default on mainnet and mutinynet,
optional with named peers on signet and regtest, absent on testnet4). It
holds no hot keys, so pair it with manual channels or any LSPS2 LSP.

`privateNode`, `routingNode` and `fullLsp` each configure their network's
node, so a network takes only one of them. `hardenedHost` hardens the host
under any of them.

```nix
services.lsp.profiles = {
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

Decide before running `lsp init`:

- Profile. `wallet-backend` runs no Lightning node and holds no sats or
  hot keys.
- Network. `mainnet` is `wallet-backend` only.
- Directory of the deployment repository.
- `routing-node`: the node's alias. `full-lsp`: the alias and the LSPS2
  fee terms.
- RGS peers, if you want RGS on `signet` or `regtest`.
- Channel peers, if any, on a node profile: each one's node id, address and
  capacity.
- Backups, if any: a directory on another disk, or S3 (bucket, endpoint,
  region, path prefix, and the host paths of the access key, secret key
  and encryption passphrase files).
- TLS proxy, if any: the domain names, and either an ACME email (with a
  DNS provider for DNS-01) or certificate and key paths.

Can wait until afterwards:

- `hardware-configuration.nix` (`git add` it), and the bootloader and SSH
  key in `host.nix`.
- `announcement_addresses`, with the network's P2P port: 39735
  (mutinynet), 49735 (testnet4), 59735 (signet) or 19735 (regtest).
- `firewall_interfaces`, DNS records and port forwarding.
- The secret files themselves, placed on the host.
- Performance and log tuning.
- Funding, channels, and a copy of the node's seed
  (`ldk-server-export-seed-<network>`): see [Bootstrap](#bootstrap).

Hard or unsafe to change after the first start on a real host:

- `network`: each network has its own state, and funds stay with the old
  one.
- `full-lsp` to `private-node` or `routing-node` on the same network is
  untested and unsafe ([spec 05](specs/05-ldk-server.md)).
- A blank `full-lsp` alias: channels opened without one are unannounced
  for good.
- Backup encryption and path prefix: a change starts a new repository.
- Never restore an old copy of `/var/lib/ldk-server-<network>`: it can
  lose the channels' funds. `[backup]` does not cover that directory.

## Deployment template

`nixosModules.deployment` reads a host's profile, network and few choices
from `lsp.toml` ([spec 11](specs/11-deployment.md)). The template is a
deployment repository around that file, with a local VM. `lsp init` asks
for the choices and writes that repository:

```sh
nix run github:amackillop/lightning-service-provider -- init my-node
```

`lsp init --help` lists the flags that skip the questions. AI agents: run
`lsp skill` for the agent deployment workflow (`nix run
github:amackillop/lightning-service-provider -- skill`). To write `lsp.toml` by
hand, start from the bare template:

```sh
nix flake init -t github:amackillop/lightning-service-provider
git init && git add -A
```

Its [README](templates/default/README.md) takes it from there.

## Status

The four service profiles install `lsp`, whose `status` subcommand reports
on the host ([spec 10](specs/10-status.md)):

```sh
lsp status           # a table of units, checks and a few facts from each service
lsp status --json    # the same as JSON
lsp status --check   # exit 1 if a unit or timer is unhealthy
lsp status --prometheus  # the same as Prometheus metrics
```

`--check` measures unit and timer health, not whether a service has
synced: an Esplora still indexing passes. A check marked
`dependency_failed_trigger` (its timer fired while, say, the backup disk
was missing) stays so until the service next completes; after fixing the
cause, `systemctl start <service>` clears it.

## Metrics

A `[metrics]` table in `lsp.toml` serves `lsp status --prometheus` and the
host's metrics from node_exporter on `127.0.0.1:9100`. With
`remote_write_url`, vmagent also pushes them ([spec 13](specs/13-metrics.md)):

```toml
[metrics]
remote_write_url = "https://metrics.example.com/api/v1/write"
remote_write_bearer_token_file = "/run/secrets/metrics-token"

[metrics.external_labels]
environment = "staging"
```

`lsp init --metrics` writes the table, and the `--metrics-*` flags its keys.

## Bootstrap

A host deployed from `lsp.toml` has `lsp bootstrap`
([spec 12](specs/12-bootstrap.md)). Run it as root; it takes the host through
chain sync, the seed backup, funding and the channels to the declared peers,
and stops where only you can act:

```toml
[[peers]]
uri = "<pubkey>@<host>:<port>"
capacity_sats = 1000000
# announce = true            # default: whether the node has an alias
# min_channel_sats = 400000  # the peer's minimum, checked at build time
```

```sh
lsp bootstrap                        # one pass (--once, the default)
lsp bootstrap --watch --json         # repeat while waiting clears the pause
lsp bootstrap --confirm-seed-backup  # after the seed is backed up off the host
lsp bootstrap --retry-peer <pubkey>  # open again after a failed or unresolved open
lsp bootstrap --reopen-peer <pubkey> # open again after the channel closed
```

It exits 0 when ready, 10 when paused, 1 on a runtime, lock or state error and
2 on a bad command line. It pauses for you to back up the seed and to send
funds, and it never repeats an open by itself. An open that timed out or whose
outcome is unknown may still fund, so `--retry-peer` then can open a second
channel. `wallet-backend` only waits for the chain to sync.

## Flake outputs

- `nixosModules.default` imports all twelve modules without enabling any
  service. Every exported module carries a deduplicating `key`, so
  `nixosModules.default` may be imported alongside individual
  `nixosModules.*`.
- `overlays.default` adds `pkgs.lsp` with the eight service packages
  (`bitcoind`, `bitcoind-mutinynet`, `blockstream-electrs`, `fulcrum`,
  `ldk-server`, `ldk-server-upstream`, `rapid-gossip-sync-server`, and
  `vss-server`) and the `lsp` command, without shadowing `pkgs.bitcoind` or `pkgs.fulcrum`. Put
  `overlays.default` before any overlay that references `final.lsp.*`.
  Do not combine an overlay that replaces `pkgs.bitcoind` with
  `final.lsp.bitcoind-mutinynet` with `services.lsp.useVersionLockedPkgs = false`:
  `mkPackages` would then receive the already-patched `pkgs.bitcoind`.
- `packages.<system>.lsp`, also the default package, is the `lsp` command:
  `init`, `bootstrap`, `status` and `skill`
  ([spec 11](specs/11-deployment.md)).
- `services.lsp.useVersionLockedPkgs` defaults to `true`, picking this
  flake's pinned `packages.<system>` as each module's default `package`.
  Set it to `false` to build default service packages from the host's
  `pkgs`, with two exceptions that always stay fixed:
  `blockstream-electrs` comes from this flake's `electrs` input (so the
  crate and its linked RocksDB stay matched), and runtime helpers
  (`postgresql_18`, `nginx`, `pgbackrest`, `coreutils`, `openssl`,
  `iproute2`, `util-linux`, `jq`, and regtest's `bitcoind`, `socat`, and
  `curl`) always follow the host's `pkgs`.
- Flake outputs target `x86_64-linux` and `aarch64-linux`. On
  `x86_64-linux`, `just check` evaluates `aarch64-linux` derivations for
  the eight service packages without building or VM-testing them on
  `aarch64-linux`.

## CVE scan

```sh
just cve-scan                      # flags go to vulnix
just cve-scan -w whitelist.toml    # leave out advisories already triaged
```

It builds `nixosConfigurations.cve-scan`, a representative LSP host on
mutinynet ([nix/cve-scan.nix](nix/cve-scan.nix)), and runs
`vulnix --closure` over the result, matching the names and versions of
the runtime closure's derivations (glibc, OpenSSL, nginx, PostgreSQL,
pgBackRest and so on) against NVD. `just check` only evaluates that host.

A clean result covers less than it may seem to:
- The Linux kernel is not checked: vulnix 1.12.5 reads only NVD's
  application entries, and NVD files the kernel as an operating system.
- Rust crates compiled into `electrs`, `ldk-server`, RGS and `vss-server`
  are not checked; that takes `cargo-audit` on each `Cargo.lock`.
- Names match literally, so a package named unlike its NVD product, such
  as `bitcoind-mutinynet`, matches nothing. The reverse also happens: an
  unrelated product with the same name is reported.
- Store paths without a local deriver are skipped; `-vv` lists them.

The recipe exits 2 when an advisory is not whitelisted. vulnix also exits
2 on some of its own errors, so read the report.

## A regtest network for end-to-end tests

`nixosModules.regtest` runs these modules as one regtest network: bitcoind
with a wallet, Esplora, the LSP with spec 05's LSPS2 schedule, a payer node,
RGS and VSS ([spec 07](specs/07-regtest.md)). On a Linux host with Nix, a
user runs the network in a local VM without root, under KVM where they can
open `/dev/kvm`:

```sh
just regtest-up                    # from another repository: nix run <this flake>#regtest-vm -- up
. ~/.local/state/lsp-regtest/env   # or $XDG_STATE_HOME/lsp-regtest/env: endpoints, node ids, credentials
just regtest-down
```

`up` starts on a new disk and returns once every service answers. By default
every port is forwarded on 127.0.0.1 alone; `--client-bind IPV4` binds the
four client ports (`esplora`, `lsp_p2p`, `rgs`, `vss`) to that interface
address (refusing `0.0.0.0`) while keeping the five admin ports on 127.0.0.1.
`--offset N` moves all ports by N, past a port that is taken, and
`nix run .#regtest-vm -- ports` lists them. A second copy takes both
`--offset N` and its own `--dir DIR`, and so do its `down` and `ssh`.
`--keep` reuses the last disk.

A client's tests drive it from the host:
- Mine and fund through bitcoind's RPC as `$REGTEST_BITCOIND_RPC_USER`:
  `createwallet`, `getnewaddress`, `generatetoaddress` 101 blocks to that
  address so its first coinbase matures, then `sendtoaddress` to a node's
  address and mine a block to confirm it. After an `up --keep`,
  `loadwallet` the wallet again.
- Call the LSP and the payer at `$REGTEST_LSP_GRPC` and `$REGTEST_PAYER_GRPC`
  with the certificate and macaroon the env file names, as
  `ldk-server-cli -b "$REGTEST_LSP_GRPC" -t "$REGTEST_LSP_TLS_CERT" -m "$(cat "$REGTEST_LSP_MACAROON")"`.
- Point the client's own nodes at `$REGTEST_LSP_P2P`, `$REGTEST_ESPLORA_URL`,
  `$REGTEST_RGS_URL` and `$REGTEST_VSS_URL`.
- Run a command in the guest with `nix run .#regtest-vm -- ssh -- <command>`,
  for instance `systemctl restart rgs-regtest` for a snapshot with the
  channels announced since its start.

How to work on this repository is in [AGENTS.md](AGENTS.md).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or
[MIT license](LICENSE-MIT), at your option.
