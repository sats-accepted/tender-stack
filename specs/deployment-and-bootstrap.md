# Deployment and bootstrap

This document specifies the `tender-stack.toml` deployment contract, the unified `tender-stack`
CLI (`init`, `bootstrap`, `status`, `utxo-pool`, and `skill`), host health reporting, and
the resumable bootstrap state machine. Pinned upstream, protocol, and systemd
facts live in `specs/upstream-evidence.md`.

## Motivation and rejected alternatives

`nixosModules.deployment` turns `tender-stack.toml` into module options and host
manifests so an operator can deploy any profile without learning every service
option first. `tender-stack` writes deployments, checks health, and runs post-boot
bootstrap.

Rejected alternatives:

- **Nix attribute set or `settings` option.** Operators would need
  module-system knowledge, and a second path would duplicate profile options.
- **Secrets in `tender-stack.toml`.** Nix copies `configFile` to world-readable
  `/nix/store`.
- **`OnFailure=` unit alerting.** Deferred until a host consumer exists.
- **Systemd auto-open timer.** Unattended opens spend funds unreviewed.
- **`push_sats` in `[[peers]]`.** Channel opens never push funds to peers.
- **Python or shell scripts around `ldk-server-cli`.** `tender-stack-bootstrap` and
  `tender-stack-status` have no crate deps outside `tools/`; `tender-stack-status` runs no
  shell and dials the Esplora address directly (proxy-env-immune),
  `tender-stack-bootstrap` persists state against duplicate opens, and the `tender-stack`
  front end adds `clap` (enforcing non-echo parsing) and `git` on `PATH`
  (for `tender-stack init`).

## Deployment file (`tender-stack.toml`)

When `services.tender-stack.deployment.configFile` is `null` (default),
`nixosModules.deployment` sets nothing. It works without
`nixosModules.default`. Full key tables and assertions live in
`nix/deployment/schema.nix` and `nix/deployment/module.nix`.

### Schema strictness, profile matrix, and cross-key rules

Three top-level keys are required: `schema_version = 1`, `profile`, and
`network` (`mainnet`, `mutinynet`, `testnet4`, `signet`, or `regtest`). New
optional tables and `[[peers]]` entries do not bump `schema_version`.

| Capability | `private-node` | `routing-node` | `wallet-backend` | `full-lsp` |
| ---------- | -------------- | -------------- | ---------------- | ---------- |
| `mainnet` | Refused | Refused | Allowed | Refused |
| `[node]` | No `alias` or `announcement_addresses` | `alias` required | Refused | Allowed |
| `[lsps2]` | Refused | Refused | Refused | Required |
| `[utxo_pool]` | Refused | Refused | Refused | Allowed |
| `[wallet_backend]`, `[backup]`, `[proxy]` | Refused | Refused | Allowed | Allowed |
| `[[peers]]` | Allowed | Allowed | Refused | Allowed |

Evaluation fails on any undeclared key, wrong type, key starting with `_`,
string where a table belongs, or missing required key anywhere in the file,
including under disabled tables. Profile and cross-key rules fail as
assertions naming the TOML keys, and while any fails the module sets nothing
else.

Cross-key rules enforced at evaluation:

- `lsps2.client_trusts_lsp = true` requires `existing_client_buys` set to
  `open` or `splice_or_open`.
- `lsps2.require_token_file` sets a non-store secret path without `%` for
  `LDK_SERVER_LSPS2_REQUIRE_TOKEN`.
- `[utxo_pool]` is allowed only with `profile = "full-lsp"` (`enable` defaults
  to `true` when the table is present). When enabled, `target_utxo_sats` and
  `max_fee_rate_sat_per_vb` are required, `target_utxo_count` must exceed
  `min_utxo_count`, and `max_daily_fee_sats` must be at least
  `max_total_fee_sats`.
- On `testnet4`, `wallet_backend.rgs.enable = true`, `rgs.peers`,
  `rgs.snapshot_interval`, `[wallet_backend.rgs.pruning]`, and `[proxy.rgs]`
  (with proxy on) are refused. `rgs.peers`, `rgs.snapshot_interval`, and
  `[wallet_backend.rgs.pruning]` are refused whenever RGS is off (including
  omitted `enable` on `regtest` or `signet`). `rgs.snapshot_interval` accepts
  hourly divisors of `86,400` and defaults to `10,800` s (3 hours), with
  `3,600` s (1 hour) available as an opt-in. Under
  `[wallet_backend.rgs.pruning]`, `max_channels = 0` or `max_nodes = 0` maps to
  NixOS `null` (unbounded, overriding the network default because TOML has no
  `null` literal; omitting them keeps the network default, `26,000` / `6,500` on
  `mainnet` and `mutinynet` where pruning defaults on). When pruning is
  effectively enabled, at least one of `max_channels`, `max_nodes`, or
  `min_capacity_sats > 0` must be active, `pinned_nodes` entries must be unique,
  and `pinned_nodes` count must not exceed `max_nodes`; when
  `wallet_backend.rgs.pruning.enable = false`, keeping `pinned_nodes` or
  other pruning keys configured is allowed so disabling pruning stays a one-line
  edit (on `regtest` and `signet`, where pruning defaults off, setting pruning
  keys while omitting `enable` is refused so caps are never silently ignored).
  `check_utxo_spentness` (default `false`), `utxo_recheck_secs` (default
  `21600`), `utxo_exclusion_delay_blocks` (default `72`, minimum `1`), and
  `utxo_max_new_absent_pct` (default `5`, range `1` to `100`, where `100`
  disables the percentage mass-spend breaker) follow the same RGS-enabled and
  non-`testnet4` guards; keeping `check_utxo_spentness = true` with
  `enable = false` is allowed (omitting the env vars so disabling pruning stays
  a one-line edit).
- `network = "mainnet"` with `profile = "wallet-backend"` requires `[backup]`
  (either POSIX/S3 backups or `backup.acknowledge_no_backup = true` for
  disposable test setups; `tender-stack init` exposes `--acknowledge-no-backup`
  and refuses a mainnet `wallet-backend` without backups or that flag).
  `backup.acknowledge_no_backup = true` explicitly acknowledges running
  `vss-server` on `mainnet` without backups, skips the POSIX/S3/encryption
  rules below, and refuses any combination with `backup.type = "s3"`,
  `backup.directory`, `[backup.s3]`, or `backup.encryption`. Otherwise,
  `backup.type = "posix"` requires `directory` and refuses `[backup.s3]`.
  `backup.type = "s3"` requires `[backup.s3]` and `encryption.enable = true`,
  and refuses `directory`. `passphrase_file` is required with
  `encryption.enable = true` and refused without it.
- With proxy and ACME on, each `domain` has at least two labels, `email` is
  `local@domain` without whitespace (where `domain` is a DNS hostname of at
  least two labels), and
  `dns_provider` allows only `A-Z`, `a-z`, `0-9`, `.`, `_`, and `-`.
- `[metrics]` is off when absent, empty enables `node_exporter` alone, and
  `remote_write_url` adds `vmagent`. Other `[metrics]` keys (except
  `node_exporter_port` and an empty `external_labels`) require
  `remote_write_url`. `external_labels` keys
  start with a letter followed by letters, digits, and `_` (no leading `_`),
  and values contain no ASCII control chars (in `tender-stack.toml` only, not Nix).
- `[[peers]]` node IDs are unique, `capacity_sats >= min_channel_sats` (both
  1,000 to 100,000,000,000), and `announce = true` is refused under
  `private-node` and under `full-lsp` without `node.alias`.

### Priority, overrides, backups, and secret boundaries

- **Overrides and defaults.** Uses `lib.mkDefault`, except
  `networking.hostName` at priority 900, so plain host Nix definitions win. Unset keys
  without defaults set nothing. Keys with defaults apply when their outer
  table is present (`[host]` always counts), except `backup.type = "posix"`
  and `encryption.enable = false`. `proxy.vss.max_request_body_size` defaults
  to 16,777,216 only while the proxy is on and `[proxy.vss]` is set.
- **Network, backup, and host-only options.** Change `network` only in
  `tender-stack.toml` (Nix profile overrides leave service settings on the file's
  network). Overriding `backup.type` to `posix` in Nix also needs
  `lib.mkForce null` on `s3`. Node port and S3 CA certificate have no TOML key
  (set in Nix). Listeners stay on loopback and no port opens unless `[node]`,
  `[bitcoind.p2p]`, or `[proxy]` says so.
- **S3 layout and encryption.** S3 uses `<path_prefix>/vss-<net>-postgresql`
  and `<path_prefix>/rgs-<net>-postgresql` (`path_prefix` starts with `/`, no
  trailing slash, not `/` alone). Encryption applies to VSS and, while
  `rgs.<net>.enable` is on, to RGS.
- **Secrets.** Paths must sit outside `/nix/store` with no `%`. `tender-stack.toml` is
  world-readable in `/nix/store`, though named secret files are not.
- **Nix versus `tender-stack init` strictness.** `tender-stack init` also refuses blank or
  multi-line `node.alias`, Unicode whitespace in `proxy.acme.email`, firewall
  interfaces outside 1 to 15 chars of `A-Z`, `a-z`, `0-9`, `.`, `_`, `-` (or
  `.`, `..`, IPv4), invalid `rgs.peers` hosts or ports outside 1 to 65535, and
  secret paths reaching `/nix/store` via `//`, `/./`, `/../` or holding a line
  break or NUL.

### Host manifests

- `/etc/tender-stack/status.json` is written when `services.tender-stack.status.enable` is on
  (default off, on by default under all four profiles), which also installs
  `tender-stack`. It lists enabled daemons (including `snapshot_stats` and
  `utxo_check_stats` on `rgs`,
  and `utxo_pool_status_file` and `utxo_pool_interval_secs` on `ldk-server`
  when `utxoPool.enable` is on),
  oneshot checks with their timers (including `tender-stack-utxo-pool-<net>`
  when `utxoPool.enable` is on), wrappers under `/run/current-system/sw/bin`,
  and per-network client-facing `pairing` endpoints (Esplora, VSS, RGS,
  pruned RGS when pruning is enabled, LDK Server address, and
  `lsps2_token_required`, preferring enabled proxy HTTPS domains over direct
  `http://` targets). When `relay` or `relay-client` is enabled, it also adds
  optional `tools.ip` and `wireguard_tunnels` (interface name plus local and
  peer tunnel IPv4 addresses with their NixOS option hints), omitted on hosts
  without either tunnel module.
- `/etc/tender-stack/bootstrap.json` is written when `configFile` is set. It reads
  `node.alias`, LSPS2 terms, and each peer's `announce` from resolved node
  options so host Nix overrides win (unset `announce` defaults to true when
  the node has an alias). Setting `configFile` installs `tender-stack`, registers
  `/var/lib/tender-stack-bootstrap/<net>`, and fails evaluation if
  `services.tender-stack.status.enable` is off or a peer sets `announce = true` without
  an alias.

## Unified `tender-stack` CLI

`packages.<system>.tender-stack` (also `packages.<system>.default`) puts `git` on
`PATH` and exposes `init`, `bootstrap`, `status`, `utxo-pool`, and `skill`. `tender-stack skill` and
`tender-stack init --skill` print `skills/deploy-tender-stack/SKILL.md` byte for byte and write
nothing.

### Secret non-echo invariant

`tools/tender-stack/src/main.rs` parses with `clap` `try_parse_from` and
`tools/tender-stack/src/usage.rs` formats refusals from `ErrorKind`. `tender-stack init` uses
its own parser in `tools/tender-stack-init/src/cli.rs`. No error ever echoes a secret
path value. Unreadable command lines never repeat typed values, unknown flags
print their name without attached values, and stray args report by position.
Non-secret validation errors in `tools/tender-stack-init/src/validate.rs` (such as
`host.hostname` or `proxy.acme.email`) may print the rejected value.

### Exit codes and JSON contracts

| Subcommand | Exit codes | JSON output contract |
| ---------- | ---------- | -------------------- |
| `tender-stack init` | `0` success, `1` validation, downgrade, abandoned prompt, or I/O error, `2` usage or non-TTY stdin | `--json` (`tools/tender-stack-init/src/json.rs`) emits one JSON object to stdout and nothing to stderr, with `error_kind` in `usage`, `validation`, `downgrade`, or `io`. Requires `--non-interactive`, conflicts with `--toml-only -`. Unreadable command lines with `--json` still emit JSON. `--help`, `--version`, and `--skill` print text. Stdout write failures report on stderr. |
| `tender-stack status` | `0` ok (or valid manifest without `--check`), `1` unhealthy or manifest error, `2` usage (including `--prometheus` with `--json` or `--pairing`) | `--json` (`tools/tender-stack-status/src/verdict.rs`) emits one JSON object (`--pairing --json` emits `healthy` and `pairing` from `tools/tender-stack-status/src/pairing.rs`). Manifest read, parse, or use errors emit `ok: false` and `error_kind: "manifest"`. |
| `tender-stack utxo-pool` | `0` inspect, broadcast, dry-run, or typed policy skip, `1` RPC, manifest, config, or status-file error, `2` usage | `--json` (`tools/tender-stack-utxo-pool/src/model.rs`) emits one JSON object with `ok: true`, `mode` (`"inspect"` or `"split"`), and outcome fields (or `ok: false` and `error_kind` in `manifest`, `config`, `rpc`, `status_file`, or `usage`). |
| `tender-stack bootstrap` | `0` ready, `10` paused, `1` runtime, lock, or state error, `2` usage or disallowed flag | `--json` (`tools/tender-stack-bootstrap/src/report.rs`, `error.rs`) emits one JSON line per report. `--watch` prints and flushes only when the pause or a peer's state changes (moving block heights during sync do not trigger output). |

### `tender-stack init` safety and file generation

`tender-stack init <dir>` creates a repo from `templates/default` with the written
`tender-stack.toml` replacing the template's file. `tender-stack init --toml-only [path|-]`
writes `tender-stack.toml` alone (`-` for stdout).

- **Interactive and flag modes.** Interactive mode prompts on stderr in
  profile-scoped `[step/total]` groups (advanced groups on request, blank
  `full-lsp` alias skips `advertise_service`, back-out for RGS without public
  peers, S3, and proxy), refuses non-TTY stdin, never asks for secret values,
  writes nothing if input ends early, and writes after confirmation (blank
  confirms). `--non-interactive` reads deployment flags (refused otherwise).
  Profile-disallowed, repeated scalar, conflicting, or missing-dependency
  flags fail (explicit `--lsps2-*` overrides `--lsps2-preset default`). Any
  value or combination failing a schema rule or module assertion is refused
  and writes nothing. Without `--json`, post-write stderr lists written files,
  required host secret paths, and next repo commands (stdout writes emit only
  prompts and warnings).
- **Template hosts and local VM.** `templates/default` builds
  `nixosConfigurations.node` for whichever architecture (`x86_64-linux` or
  `aarch64-linux`) `hardware-configuration.nix` sets in
  `nixpkgs.hostPlatform`. `just vm` (`tender-stack-vm`) forwards no host ports by
  default; `--expose-loopback` appends `127.0.0.1` `QEMU_NET_OPTS` forwards for
  enabled client-facing ports (Esplora, Fulcrum, VSS, RGS HTTP, LDK Server P2P,
  and proxy `127.0.0.1:8443` to guest `443` when enabled) read from
  `virtualisation.vmVariant`, never `bitcoind` RPC, `ldk-server` gRPC, or
  metrics. `vm.nix` binds unproxied client services (and the proxy, when
  enabled) to `0.0.0.0`, opens `eth0`, disables `proxy.proxyProtocol` (clearing
  `trustedProxies`), disables `relay-client`, and raises
  `proxy.acme.certCheckGraceSeconds` to one year in the VM variant (overriding
  host settings in the VM alone) so forwarded traffic reaches them and offline
  `minica` placeholders or unreachable remote relays do not stall
  `tender-stack bootstrap`.
- **Files and git.** Written files are `0644`, created directories `0755`.
  Unless `--no-git` is set, runs `git init -b main` when `.git` is absent and
  `git add -f` on written files, with all `GIT_*` variables stripped.
- **Overwrite safety.** Without `--force`, `tender-stack init` checks every target path
  first and refuses to overwrite any file or symlink. With `--force`, it
  replaces `tender-stack.toml` atomically, adds missing template files, leaves other
  files untouched, and lists kept untracked files with `git add`. It refuses
  symlinked, unreadable, or non-UTF-8 `tender-stack.toml`. `--toml-only` matches this.
- **Fork-downgrade guard.** Replacing `tender-stack.toml` refuses moving `full-lsp` to
  `private-node` or `routing-node` on the same network unless
  `--allow-fork-downgrade` is passed or the user types `downgrade`. It reads
  `profile` and `network` above the first table (unknown profile counts as
  `full-lsp`, unknown or absent network counts as same). The guard inspects
  only the replaced file and cannot see node state, writes to stdout or
  another path, or an earlier move through `wallet-backend`.
- **Commented defaults and warnings.** Unset optional keys and tables known to
  `tender-stack init` appear only as profile- and network-scoped comments with
  that network's ports, never as active keys (avoiding overrides of defaults
  such as Fulcrum's `txindex`; `[utxo_pool]` and `[wallet_backend.rgs.pruning]`
  are not emitted by `tender-stack init`). Set `[backup]`, `[proxy]`, or `[metrics]` tables omit unset
  keys. `tender-stack init` writes with a warning when a non-loopback listener lacks
  `firewall_interfaces`, when `node.announcement_addresses` are set while
  `node.bind_address` is loopback, when any peer has `capacity_sats < 20_000`, or when
  LSPS2 terms reach a 2% fee (`opening_fee_ppm >= 20_000` or
  `min_opening_fee_msat` at least 2% of `min_payment_size_msat`),
  `min_payment_size_msat < 1_000_000`, or `inbound_splice_min_depth = 0`.

## Host health (`tender-stack status`)

`tender-stack status` reads `--manifest`, else `TENDER_STACK_STATUS_MANIFEST`, else
`/etc/tender-stack/status.json` (`nix/status/module.nix` defines the watched units),
prints a table by default, changes nothing, runs no shell, adds no privilege,
unit, or listener, and queries services through wrappers that drop root. A
manifest that cannot be read, parsed, or used exits 1 and names the path and
bad member.

### Health checks, readiness, details, and timeouts

`--check` judges systemd unit and timer health, not sync readiness (an
indexing Esplora passes). `--ready` is a strict superset of `--check` that
exits 1 whenever any unit or check is unhealthy, any service probe reports an
`error`, or any enabled service is not yet synced or ready. `--ready` conflicts
with `--check`, `--prometheus`, and `--pairing` (exit 2). Text output under
`--ready` appends `readiness: ready` or `readiness: not ready` followed by one
bullet per blocking reason; `--json` always includes `"ready"` (`true`/`false`)
and `"not_ready"` (an array of `{subject, code, detail}` objects) alongside
`"healthy"`, `"units"`, `"checks"`, and `"services"`. When
`wireguard_tunnels` is present in the manifest, `tender-stack status` probes
`ip -4 -j route show` (table `main`) and `ip -4 -j route show table local`
without failing `--check` or `--ready`, ignoring the configured WireGuard
interface, gateway-backed routes to another next hop, gateway-less `default`
or split-default routes, and non-unicast aggregates shorter than `/32` (only
tables `main` and `local` are queried, not custom policy-routing tables). It
appends a `route warning:` line in text output (including `--ready`) for each
non-WireGuard on-link subnet, local-address, gateway-match, or `/32`
non-unicast collision (or probe failure), and adds `"route_overlaps"` (an
array, or `null` with `"route_overlaps_error"` when probing fails) in
`--json`. Hosts without `wireguard_tunnels` skip `ip` and omit those JSON
keys.

Readiness rules for healthy daemons:

- **`bitcoind`**: RPC reachable, `initial_block_download` is `false`, and
  `blocks == headers`.
- **`esplora`**: HTTP `/blocks/tip/height` reachable, and when local `bitcoind`
  for the same network is also in the manifest, `tip_height` within 1 block of
  `bitcoind`'s `blocks` (the same 1-block tolerance `tender-stack bootstrap`
  applies to `ldk-server`).
- **`rgs`**: `update_time.txt` present and parseable (a missing file during
  initial sync fails `--ready` even while `rgs-<net>-freshness-check` is in
  initial-sync grace) and `age_seconds <= max_age_secs` (manifest
  `max_age_secs`, defaulting to `snapshotInterval + 3600`: `14400` at
  `10,800` s and `7200` at `3,600` s).
- **`ldk-server`**: all gRPC and status probes free of `error` (a `"skipped"`
  `utxo_pool` is ready), `node.best_block_height` present, and when local
  `bitcoind` for the same network is in the manifest, `best_block_height`
  within 1 block of `bitcoind`'s `blocks` (matching `tender-stack bootstrap`).
- **`vss-server`, `fulcrum`, `proxy`, `relay`, `relay-client`, `metrics`**:
  healthy daemon and timer checks with zero probe errors (for `vss-server`, a
  `null` `backup` when backups are disabled is ready; a `backup.error` fails
  `--ready`).

A daemon is healthy when loaded and active. A check
is healthy when its timer is loaded and active with `LastTriggerUSecMonotonic`
read via `busctl` before the service (avoiding concurrent-trigger races), its
service is loaded, and either:

- its condition check skipped the latest run (`ConditionResult=no` with
  `ConditionTimestampMonotonic > 0` and
  `ConditionTimestampMonotonic >= LastTriggerUSecMonotonic`), evaluated before
  `failed` or `bad_result` for any check unit in `/etc/tender-stack/status.json`
  (currently only `tender-stack-utxo-pool-<net>.service` sets
  `ConditionPathExists=`), so first-boot absences and post-revocation skips
  report a distinct healthy `"skipped"` state (`healthy: true`,
  `state: "skipped"`, `reason: null`) without mislabeling never-evaluated units
  (`ConditionTimestampMonotonic == 0`); or
- its service is not failed with `Result` `success` or empty, and if inactive
  with no queued job then `InactiveEnterTimestampMonotonic` is after
  `LastTriggerUSecMonotonic` (`healthy: true`, `state: "ok"`, `reason: null`).

That catches `dependency_failed_trigger` (such as an unmounted backup disk
leaving the service `inactive` with `Result=success`) without reboot false
positives for `Persistent=true` timers. It persists until a run of the service
completes (up to a whole backup schedule period); fixing the cause and running
`systemctl start <service>` clears it. Every check entry in `--json` carries
`"state"` (`"ok"`, `"skipped"`, or `"unhealthy"`).

`systemctl` and `busctl` calls have a 5 s timeout (failure, timeout, or bad
output marks the unit unhealthy). Esplora tip height uses a `TcpStream`
HTTP/1.0 `GET` straight to the address in the manifest (proxy-env-immune)
with a 5 s connect timeout and a shared 5 s write-and-read deadline,
accepting only status 200 and failing on a body cut short of
`Content-Length` within the bytes read.

For healthy daemons, `services.<kind>.<net>` reports `bitcoind` (chain,
blocks, headers, IBD), `esplora` (tip height), `rgs` (`update_time.txt` time,
age, freshness `Result`, `snapshot_stats` from `symlinks/snapshot_stats.json`,
and `utxo_check_stats` from `symlinks/utxo_check_stats.json`, both omitted only
on `NotFound` and reported as `{"error": ...}` on permission, I/O, JSON parse,
or missing or mistyped field errors; when `utxo_check_degraded` or
`utxo_mass_spend_breaker_tripped` is `true`, text output appends an
`rgs <net> warning:` line without failing `--check`, `--ready`, or
`rgs-<net>-freshness-check`), `vss-server` (pgBackRest status and last backup when
backups are on), and `ldk-server` (node ID, best block height, channel count, balances,
`funding_coins` when the package declares
`passthru.tender-stack.lsps2FundingCoins`, and `utxo_pool` from
`utxo_pool_status_file` when `utxoPool.enable` is on, reporting
`{"skipped": true, "reason": "unit condition not met (utxo-split.macaroon or tls.crt absent; check first-boot startup, .utxo-split-revoked, or root-name collision)"}`
while `tender-stack-utxo-pool-<net>.service` is `"skipped"`
and `{"error": "permission denied (run as root)"}` for unprivileged callers).
Any fact that cannot be read becomes an `error` string and does
not change `healthy`, though it does fail `ready` (`--ready`). As non-root, all
units are still judged and facts behind a group or service user become `error`
strings (so `--ready` requires root on hosts with privileged probes). The
report holds no secret, cookie, or mnemonic.

### Client pairing (`tender-stack status --pairing`)

`tender-stack status --pairing` (`tools/tender-stack-status/src/pairing.rs`) prints copy-pasteable
`KEY=VALUE` endpoints per network (`ESPLORA_URL`, `VSS_URL`, `RGS_URL`,
`RGS_PRUNED_URL`, `LSP_NODE_ID`, `LSP_ADDRESS`, and `LSP_PEER`) for configuring
an `ldk-node` wallet client, omitting disabled services, RGS instances with
neither `http.enable` nor a proxy vhost, `RGS_PRUNED_URL` when RGS pruning is
disabled, networks with no client-facing endpoint, and unreadable live node
IDs. `RGS_URL` points to the unpruned `/snapshot/v2` stream for full-RAM
clients; `RGS_PRUNED_URL` (`"rgs_pruned"` in `--pairing --json`, `null` when
pruning is off or RGS is unreachable) points to `/snapshot/v2/pruned` for
memory-bounded clients. When `RGS_PRUNED_URL` is emitted, text output appends
a `# Note:` warning that `RGS_PRUNED_URL` is the bounded stream and that moving
a client with a persisted `NetworkGraph` between the two streams requires
resetting its persisted graph and RGS sync timestamp to `0`
(`specs/architecture.md`). Each endpoint uses the enabled TLS proxy domain when
fronted by `services.tender-stack.proxy`, falling back to the service's direct `http://`
address (with IPv6 bracketed and wildcard binds mapped to loopback) and, for
`LSP_ADDRESS`, the first `announcementAddresses` entry before the listener
address. When `lsps2.requireTokenFile` is configured on an enabled
`ldk-server`, text output appends a `# Note:` comment warning that clients must
also configure the LSPS2 token out of band (never reading or printing the
secret), and `--pairing --json` sets `"lsps2_token_required": true` (otherwise
`false`). `--pairing --json` renders `{healthy, pairing}` as one JSON object.
`--pairing` conflicts with `--prometheus` and never discloses secrets.

### Prometheus exposition

`tender-stack status --prometheus` (`tools/tender-stack-status/src/prometheus.rs`) emits
Prometheus 0.0.4 gauges only, writing `# HELP` and `# TYPE` once per family
and escaping `\`, `"`, and newline in label values. A bad manifest writes to
stderr, exits 1, and prints no metrics. Labels are strictly bounded to
`{unit, kind, network, timer}` from the manifest (zero node IDs, peer keys,
error strings, backup labels, or paths). Missing facts and empty families are
omitted (never `0`). `tender-stack-metrics-collect.service` and its timer are excluded
from `/etc/tender-stack/status.json` so a failed collector shows as a stale
`tender_stack_status_scrape_timestamp_seconds`.

Metric families (`1` healthy, `0` unhealthy, and `tender_stack_bitcoind_ibd` is `1`
during IBD): `tender_stack_healthy`, `tender_stack_status_scrape_timestamp_seconds`,
`tender_stack_unit_healthy{unit,kind,network}` (helper units use `kind="helper"` and
`network=""`), `tender_stack_check_healthy{unit,timer}`, and `{network}` detail gauges
`tender_stack_bitcoind_blocks`, `tender_stack_bitcoind_headers`, `tender_stack_bitcoind_ibd`,
`tender_stack_esplora_tip_height`, `tender_stack_rgs_update_timestamp_seconds`,
`tender_stack_rgs_age_seconds`, `tender_stack_rgs_dual_endpoints` (`1` when
both unpruned `/snapshot/v2` and pruned `/snapshot/v2/pruned` are published,
`0` otherwise), `tender_stack_rgs_channels_kept`,
`tender_stack_rgs_channels_candidate`, `tender_stack_rgs_nodes_kept`,
`tender_stack_rgs_nodes_candidate`, `tender_stack_rgs_pinned_nodes`,
`tender_stack_rgs_pinned_channels`, `tender_stack_rgs_channels_entered_7d`,
`tender_stack_rgs_channels_evicted_7d`, `tender_stack_rgs_nodes_entered_7d`,
`tender_stack_rgs_nodes_evicted_7d`,
and (once `symlinks/utxo_check_stats.json` exists)
`tender_stack_rgs_utxo_check_degraded`,
`tender_stack_rgs_utxo_mass_spend_breaker_tripped`,
`tender_stack_rgs_utxo_breaker_observed_absent`,
`tender_stack_rgs_utxo_excluded_channels`,
`tender_stack_rgs_utxo_absent_grace_channels`,
`tender_stack_rgs_utxo_unchecked_channels`,
`tender_stack_rgs_utxo_needs_backfill_channels`,
`tender_stack_rgs_utxo_requests`,
`tender_stack_rgs_utxo_backfill_blocks`,
`tender_stack_rgs_utxo_txid_refresh_blocks`,
`tender_stack_rgs_utxo_check_duration_seconds`, and
`tender_stack_rgs_utxo_last_tip_height` (omitted when `null`),
`tender_stack_vss_backup_status_code`,
`tender_stack_vss_last_backup_timestamp_seconds` (once a backup exists),
`tender_stack_ldk_best_block_height`, `tender_stack_ldk_channels`,
`tender_stack_ldk_onchain_balance_sats`, `tender_stack_ldk_spendable_onchain_balance_sats`,
`tender_stack_ldk_anchor_reserve_sats`, `tender_stack_ldk_lightning_balance_sats`,
and (when the `ldk-server` package declares `lsps2FundingCoins`)
`tender_stack_lsps2_confirmed_utxo_count`,
`tender_stack_lsps2_confirmed_utxo_total_sats`,
`tender_stack_lsps2_confirmed_utxo_largest_sats`,
`tender_stack_lsps2_unconfirmed_change_sats`,
`tender_stack_lsps2_active_buy_reservations`,
`tender_stack_lsps2_pending_split_age_blocks` (omitted when no split is pending),
`tender_stack_lsps2_signed_splice_age_secs` (omitted when no signed splice
is awaiting negotiation completion), and (when `utxoPool.enable` is on)
`tender_stack_lsps2_utxo_pool_blocked` (`1` when the latest split check was
blocked by `ReservePreservationBlocksSplit`, `LastConfirmedCoinProtected`,
`InsufficientOversizedCoins`, `FeeRateExceedsCap`, `TotalFeeExceedsCap`, or
`DailyFeeBudgetExceeded`, `0` otherwise, and omitted when
`tender-stack-utxo-pool-<net>.service` is `"skipped"`, when `last-run.json` is
unreadable, or when `last-run.json` is older than
`max(3 * utxo_pool_interval_secs, 900 s)`).

## UTXO pool maintenance (`tender-stack utxo-pool`)

`tender-stack utxo-pool` (`tools/tender-stack-utxo-pool/`) wraps
`ldk-server-cli` with a 25 s deadline to inspect or replenish confirmed LSPS2
funding coins without duplicating gRPC or macaroon logic:

- **Target resolution.** By default, resolves `ldk-server-cli-<net>` from
  `--manifest`, else `TENDER_STACK_STATUS_MANIFEST`, else
  `/etc/tender-stack/status.json` (accepting `--network` when multiple
  `ldk-server` networks are enabled). Passing any direct connection flag
  (`--cli-bin`, `--base-url`, `--macaroon-file`, `--tls-cert`, `--config`)
  bypasses the manifest and invokes `ldk-server-cli` directly, passing
  `--macaroon-file` (never `--macaroon`) so credentials never appear on argv
  and rejecting `--base-url` values carrying `http://` or `https://`.
- **Modes.** `--inspect` calls `get-funding-coins` read-only (optional
  `--min-utxo-sats`). Without `--inspect`, calls `split-utxos` under server
  `[wallet.utxo_split]` policy, accepting `--dry-run` (zero mutation) and
  tighter caps (`--max-fee-rate-sat-per-vb`, `--max-total-fee-sats`,
  `--max-outputs`). `--status-file` is pre-checked before running the split
  (rejecting symlinks, directories, or missing parent directories) and then
  writes non-secret `last-run.json` (mode `0644`, atomic temp-file rename
  refusing symlinks on the target and temp file while permitting a systemd
  `DynamicUser` directory symlink). If writing `--status-file` fails after a
  split completes, the command still prints the completed split outcome
  (including any broadcast `txid`, under `outcome` in `--json` mode, with
  `"may_have_broadcast": true` for a broadcast outcome and `false` for dry-run
  or skipped) before exiting `1`; if a live split fails after sending or with
  an indeterminate exit (timeout, I/O error, non-UTF-8 stdout or unparseable
  reply, signal/panic, empty stderr, `Error serializing response`, or a server
  or client transport error outside `Invalid Request`, `Authentication Error`,
  and `Permission Denied`), the error message warns that the transaction may
  still have broadcast and recommends `--inspect` (and `--json` sets
  `"may_have_broadcast": true`), while local CLI/wrapper refusals (exit 1 or 2
  with non-`Error` stderr, such as running without root or missing a macaroon
  file) and pre-broadcast server rejections omit the warning. Stderr
  classification and excerpts prefer the first line starting with `Error`,
  then skip `warning: setlocale:` lines, so leading shell or locale warnings
  do not mask the cause.
- **Scheduled execution.** Enabling `services.tender-stack.ldk-server.<net>.utxoPool`
  installs `tender-stack-utxo-pool-<net>.service` and `.timer`
  (`OnActiveSec=60s`, `OnUnitActiveSec=utxoPool.interval`,
  `RandomizedDelaySec=15s`). The unit runs as an unprivileged `DynamicUser`
  with `nix/hardening.nix`, `PrivateUsers=true`, `IPAddressDeny=any`,
  `IPAddressAllow=localhost`, `RestrictAddressFamilies=AF_INET AF_INET6`,
  `TimeoutStartSec=30s`, `ConditionPathExists` on both
  `macaroons/utxo-split.macaroon` and `tls.crt`, and `LoadCredential=` for
  those two files only, writing `last-run.json` under
  `/var/lib/tender-stack-utxo-pool-<net>`.

## Bootstrap state machine (`tender-stack bootstrap`)

`tender-stack bootstrap` runs as root and reads `--manifest`, else
`TENDER_STACK_BOOTSTRAP_MANIFEST`, else `/etc/tender-stack/bootstrap.json`. `--once` (default)
runs one pass. `--watch` repeats every `--interval` s (default 15, 1 to 3600)
while time or a deposit can clear the pause, exiting immediately on
operator-action pauses. Connection failures exit 1 under `--once` and after
three retries under `--watch`. Changes to `tender-stack.toml` take effect only after
host rebuild. The peer decides what capacity it accepts (`min_channel_sats` in
`tender-stack.toml` is build-time only), and `ldk-server-cli` parsing is tied to the
pinned revisions of our fork and upstream.

### Stages and funding math

A pass runs five stages in order and stops at the first pause: `sync`, `seed`,
`channels`, `fund`, and `verify`. `wallet-backend` runs `sync` only, and
`verify` runs on `full-lsp` only.

1. **`sync`.** Passes when `tender-stack status --json --check` is healthy, `bitcoind`
   is out of IBD with `blocks == headers`, and the node's best block is within
   one of `bitcoind`'s. A failed `bitcoind` or node query pauses with the
   failure.
2. **`seed`.** Passes once `--confirm-seed-backup` is recorded (persisted
   before the first pass, so it works during sync). Names
   `ldk-server-export-seed-<net>` without reading the seed.
3. **`channels`.** Tracks outbound channels only. Any declared peer channel
   with a funding output is recorded as opened. Each declared peer with
   channels is ready when one of its outbound channels is ready with a
   confirmation and usable, none of its channels is closing, and (if that
   peer is announced) that channel is announced with six confirmations. A
   peer's other channels do not block the stage. New opens are blocked while
   any declared peer with channels is unready, or a removed recorded peer's
   channel lacks a ready confirmation.
4. **`fund`.** Needs spendable balance covering, per unopened peer,
   `capacity_sats + fee_buffer_sats + 25,000` sat anchor reserve
   (`--fee-buffer-sats` default 2,000, range 1 to 10,000,000). On shortfall,
   saves a deposit address before printing and reuses it until funded
   (gap-limit safety). When funded, opens one channel to the first unopened
   peer in file order.
5. **`verify`.** Reports node ID, LSPS2 terms, and `lsps2_ceiling_sats` (the
   largest channel one JIT open takes from the wallet) beside spendable
   balance, listing `lsps2_jit_open` and `inbound_liquidity` as not verified.

### State, opening protocol, and channel minimums

State lives in `/var/lib/tender-stack-bootstrap/<net>/state.json` (directory `0700`,
file `0600`, atomic temp file, `fsync`, and `rename`) guarded by a `lock`
file. The directory holds no secret. `tools/tender-stack-bootstrap/src/state.rs`
refuses symlinks for the state directory, `lock`, `state.json`, and the
temporary file.

`tender-stack bootstrap` connects to the peer before recording `attempting` and running
`open-channel --wait`, so an offline peer is never left attempting
(`tools/tender-stack-bootstrap/src/state.rs`, `outcome.rs`):

| `open-channel --wait` outcome | Recorded state | Pause |
| ----------------------------- | -------------- | ----- |
| Funding transaction broadcast | `opened` | Awaiting confirmations |
| Peer rejection states a minimum | `blocked_min` (with minimum) | Below peer's minimum |
| Peer rejected otherwise | `rejected` | Rejected |
| Our side failed or server refused | `failed` | Open failed |
| Insufficient funds | `unopened` (higher balance floor) | Awaiting funds |
| Peer disconnected before open | `unopened` | Connection failed |
| Initiated and not resolved in time | `timed_out` | Open timed out |
| Anything else | `attempting` | Outcome unknown |

When several peers block `channels`, pauses follow 11-level precedence: (1)
closing, (2) awaiting confirmations, (3) announced peer with unannounced
channel, (4) awaiting six confirmations, (5) offline, (6) below peer's
minimum, (7) rejected, (8) failed, (9) timed out, (10) outcome unknown, and
(11) previously closed.

Channel-minimum parsing (`tools/tender-stack-bootstrap/src/rejection.rs`) reads only
peer-sent text (never local errors) for LND, CLN, and LDK wording, parsed
before truncating the stored message to 256 printable characters. The peer
stays blocked while `capacity_sats` is at or below the refused capacity or
below the stated minimum.

A recorded open is never auto-retried. A peer waits for the operator if
blocked, rejected, failed, timed out, unknown, or its channel is gone.
`tender-stack bootstrap` never closes channels, sends funds except opening declared
peers, or edits service config. `--retry-peer` resets a declared peer from
`attempting`, `blocked_min`, `rejected`, `failed`, or `timed_out` to
`unopened`, and `--reopen-peer` resets an `opened` declared peer with no live
or closing outbound channel to `unopened`. Both apply atomically before the
first pass. Deadlines are 30 s for queries and 90 s for opens.

## Failure modes and untested gaps

- **Up-but-useless services.** `tender-stack status --check` passes for an active
  daemon with no peers, a lagging index, or an unchecked stale backup; use
  `tender-stack status --ready` (as root) to require probe success and sync or
  snapshot readiness. `--ready` still has limits: on hosts using a remote
  `bitcoind` there is no local tip to compare Esplora or LDK Server against,
  VSS backup readiness checks probe and timer health rather than requiring a
  completed backup before the first schedule, and `--ready` does not check
  Lightning channels or liquidity. Pre-boot missed triggers are unseen, and
  queued jobs mask prior failures.
- **Unsafe fork/upstream profile switches.** Moving between `full-lsp` and
  `private-node` or `routing-node` on the same network in either direction
  is unsupported. Nix refuses `[lsps2]` on node profiles at eval time, and
  even when `[lsps2]` is removed, `ldk-server-<network>-state-guard` refuses
  startup at runtime whenever a marker or fork-only state exists (deploy the
  guard under the current profile first so pre-marker upstream nodes stamp
  their marker; `specs/ldk-server-fork.md`). `--allow-fork-downgrade` in
  `tender-stack init` is only for fresh hosts, or after exporting the seed,
  closing all channels, confirming no pending closure balances remain,
  sweeping on-chain funds, stopping `ldk-server`, and moving
  `/var/lib/ldk-server-<network>` aside.
- **Unbound P2P listener.** `[bitcoind.p2p] listen = true` without `bind`
  listens on all interfaces.
- **Nix schema error path.** Wrong types and unknown keys report under
  `services.tender-stack.deployment._settings.<path>`.
- **Locking, state, and duplicate channels.** Concurrent runs exit 1
  (`lock_busy`). Corrupt or wrong-version `state.json` exits 1
  (`corrupt_state`) untouched. Deleting `state.json` forgets attempted or
  opened peers, though funded channels are rediscovered from the node. A
  killed open leaves the peer `attempting`, resolved on a later run from node
  channels or reported as `outcome_unknown`. A lost response leaves
  `outcome_unknown`, where `--retry-peer` before the channel appears can open
  a duplicate channel. Killing `ldk-server-cli-<net>` on timeout may leave its
  child running until its wait ends (inferred). Restoring from seed on a fresh
  host requires re-confirming seed backup.

## Open questions

- Whether `tender-stack status --ready` should compare Esplora or LDK Server
  tip heights against a remote `bitcoind` when no local `bitcoind` runs on the
  host.
