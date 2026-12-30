# Deployment and bootstrap

This document specifies the `lsp.toml` deployment contract, the unified `lsp`
CLI (`init`, `bootstrap`, `status`, and `skill`), host health reporting, and
the resumable bootstrap state machine. Pinned upstream, protocol, and systemd
facts live in `specs/upstream-evidence.md`.

## Motivation and rejected alternatives

`nixosModules.deployment` turns `lsp.toml` into module options and host
manifests so an operator can deploy any profile without learning every service
option first. `lsp` writes deployments, checks health, and runs post-boot
bootstrap.

Rejected alternatives:

- **Nix attribute set or `settings` option.** Operators would need
  module-system knowledge, and a second path would duplicate profile options.
- **Secrets in `lsp.toml`.** Nix copies `configFile` to world-readable
  `/nix/store`.
- **`OnFailure=` unit alerting.** Deferred until a host consumer exists.
- **Systemd auto-open timer.** Unattended opens spend funds unreviewed.
- **`push_sats` in `[[peers]]`.** Channel opens never push funds to peers.
- **Python or shell scripts around `ldk-server-cli`.** `lsp-bootstrap` and
  `lsp-status` have no crate deps outside `tools/`; `lsp-status` runs no
  shell and dials the Esplora address directly (proxy-env-immune),
  `lsp-bootstrap` persists state against duplicate opens, and the `lsp`
  front end adds `clap` (enforcing non-echo parsing) and `git` on `PATH`
  (for `lsp init`).

## Deployment file (`lsp.toml`)

When `services.lsp.deployment.configFile` is `null` (default),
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
- On `testnet4`, `wallet_backend.rgs.enable = true`, `rgs.peers`, and
  `[proxy.rgs]` (with proxy on) are refused. `rgs.peers` is refused whenever
  RGS is off (including omitted `enable` on `regtest` or `signet`).
- `backup.type = "posix"` requires `directory` and refuses `[backup.s3]`.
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
  and values contain no ASCII control chars (in `lsp.toml` only, not Nix).
- `[[peers]]` node IDs are unique, `capacity_sats >= min_channel_sats` (both
  1,000 to 100,000,000,000), and `announce = true` is refused under
  `private-node` and under `full-lsp` without `node.alias`.

### Priority, overrides, backups, and secret boundaries

- **Overrides and defaults.** Uses `lib.mkDefault`, except
  `networking.hostName` at priority 900, so plain host Nix definitions win. Unset keys
  without defaults set nothing. Keys with defaults apply when their outer
  table is present (`[host]` always counts), except `backup.type = "posix"`
  and `encryption.enable = false`. `proxy.vss.max_request_body_size` defaults
  to 4,194,304 only while the proxy is on and `[proxy.vss]` is set.
- **Network, backup, and host-only options.** Change `network` only in
  `lsp.toml` (Nix profile overrides leave service settings on the file's
  network). Overriding `backup.type` to `posix` in Nix also needs
  `lib.mkForce null` on `s3`. Node port and S3 CA certificate have no TOML key
  (set in Nix). Listeners stay on loopback and no port opens unless `[node]`,
  `[bitcoind.p2p]`, or `[proxy]` says so.
- **S3 layout and encryption.** S3 uses `<path_prefix>/vss-<net>-postgresql`
  and `<path_prefix>/rgs-<net>-postgresql` (`path_prefix` starts with `/`, no
  trailing slash, not `/` alone). Encryption applies to VSS and, while
  `rgs.<net>.enable` is on, to RGS.
- **Secrets.** Paths must sit outside `/nix/store` with no `%`. `lsp.toml` is
  world-readable in `/nix/store`, though named secret files are not.
- **Nix versus `lsp init` strictness.** `lsp init` also refuses blank or
  multi-line `node.alias`, Unicode whitespace in `proxy.acme.email`, firewall
  interfaces outside 1 to 15 chars of `A-Z`, `a-z`, `0-9`, `.`, `_`, `-` (or
  `.`, `..`, IPv4), invalid `rgs.peers` hosts or ports outside 1 to 65535, and
  secret paths reaching `/nix/store` via `//`, `/./`, `/../` or holding a line
  break or NUL.

### Host manifests

- `/etc/lsp/status.json` is written when `services.lsp.status.enable` is on
  (default off, on by default under all four profiles), which also installs
  `lsp`. It lists enabled daemons, oneshot checks with their timers,
  wrappers under `/run/current-system/sw/bin`, and per-network client-facing
  `pairing` endpoints (Esplora, VSS, RGS, and LDK Server address, preferring
  enabled proxy HTTPS domains over direct `http://` targets).
- `/etc/lsp/bootstrap.json` is written when `configFile` is set. It reads
  `node.alias`, LSPS2 terms, and each peer's `announce` from resolved node
  options so host Nix overrides win (unset `announce` defaults to true when
  the node has an alias). Setting `configFile` installs `lsp`, registers
  `/var/lib/lsp-bootstrap/<net>`, and fails evaluation if
  `services.lsp.status.enable` is off or a peer sets `announce = true` without
  an alias.

## Unified `lsp` CLI

`packages.<system>.lsp` (also `packages.<system>.default`) puts `git` on
`PATH` and exposes `init`, `bootstrap`, `status`, and `skill`. `lsp skill` and
`lsp init --skill` print `skills/deploy-lsp/SKILL.md` byte for byte and write
nothing.

### Secret non-echo invariant

`tools/lsp/src/main.rs` parses with `clap` `try_parse_from` and
`tools/lsp/src/usage.rs` formats refusals from `ErrorKind`. `lsp init` uses
its own parser in `tools/lsp-init/src/cli.rs`. No error ever echoes a secret
path value. Unreadable command lines never repeat typed values, unknown flags
print their name without attached values, and stray args report by position.
Non-secret validation errors in `tools/lsp-init/src/validate.rs` (such as
`host.hostname` or `proxy.acme.email`) may print the rejected value.

### Exit codes and JSON contracts

| Subcommand | Exit codes | JSON output contract |
| ---------- | ---------- | -------------------- |
| `lsp init` | `0` success, `1` validation, downgrade, abandoned prompt, or I/O error, `2` usage or non-TTY stdin | `--json` (`tools/lsp-init/src/json.rs`) emits one JSON object to stdout and nothing to stderr, with `error_kind` in `usage`, `validation`, `downgrade`, or `io`. Requires `--non-interactive`, conflicts with `--toml-only -`. Unreadable command lines with `--json` still emit JSON. `--help`, `--version`, and `--skill` print text. Stdout write failures report on stderr. |
| `lsp status` | `0` ok (or valid manifest without `--check`), `1` unhealthy or manifest error, `2` usage (including `--prometheus` with `--json` or `--pairing`) | `--json` (`tools/lsp-status/src/verdict.rs`) emits one JSON object (`--pairing --json` emits `healthy` and `pairing` from `tools/lsp-status/src/pairing.rs`). Manifest read, parse, or use errors emit `ok: false` and `error_kind: "manifest"`. |
| `lsp bootstrap` | `0` ready, `10` paused, `1` runtime, lock, or state error, `2` usage or disallowed flag | `--json` (`tools/lsp-bootstrap/src/report.rs`, `error.rs`) emits one JSON line per report. `--watch` prints and flushes only when the pause or a peer's state changes (moving block heights during sync do not trigger output). |

### `lsp init` safety and file generation

`lsp init <dir>` creates a repo from `templates/default` with the written
`lsp.toml` replacing the template's file. `lsp init --toml-only [path|-]`
writes `lsp.toml` alone (`-` for stdout).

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
  `nixpkgs.hostPlatform`. `just vm` (`lsp-vm`) forwards no host ports by
  default; `--expose-loopback` appends `127.0.0.1` `QEMU_NET_OPTS` forwards for
  enabled client-facing ports (Esplora, Fulcrum, VSS, RGS HTTP, LDK Server P2P,
  and proxy `127.0.0.1:8443` to guest `443` when enabled) read from
  `virtualisation.vmVariant`, never `bitcoind` RPC, `ldk-server` gRPC, or
  metrics. `vm.nix` binds unproxied client services (and the proxy, when
  enabled) to `0.0.0.0` and opens `eth0` in the VM variant (overriding host
  bind and firewall settings in the VM alone) so forwarded traffic reaches them.
- **Files and git.** Written files are `0644`, created directories `0755`.
  Unless `--no-git` is set, runs `git init -b main` when `.git` is absent and
  `git add -f` on written files, with all `GIT_*` variables stripped.
- **Overwrite safety.** Without `--force`, `lsp init` checks every target path
  first and refuses to overwrite any file or symlink. With `--force`, it
  replaces `lsp.toml` atomically, adds missing template files, leaves other
  files untouched, and lists kept untracked files with `git add`. It refuses
  symlinked, unreadable, or non-UTF-8 `lsp.toml`. `--toml-only` matches this.
- **Fork-downgrade guard.** Replacing `lsp.toml` refuses moving `full-lsp` to
  `private-node` or `routing-node` on the same network unless
  `--allow-fork-downgrade` is passed or the user types `downgrade`. It reads
  `profile` and `network` above the first table (unknown profile counts as
  `full-lsp`, unknown or absent network counts as same). The guard inspects
  only the replaced file and cannot see node state, writes to stdout or
  another path, or an earlier move through `wallet-backend`.
- **Commented defaults and warnings.** Unset optional keys and tables appear
  only as profile- and network-scoped comments with that network's ports,
  never as active keys (avoiding overrides of defaults such as Fulcrum's
  `txindex`). Set `[backup]`, `[proxy]`, or `[metrics]` tables omit unset
  keys. `lsp init` writes with a warning when a non-loopback listener lacks
  `firewall_interfaces`, when `node.announcement_addresses` are set while
  `node.bind_address` is loopback, when any peer has `capacity_sats < 20_000`, or when
  LSPS2 terms reach a 2% fee (`opening_fee_ppm >= 20_000` or
  `min_opening_fee_msat` at least 2% of `min_payment_size_msat`),
  `min_payment_size_msat < 1_000_000`, or `inbound_splice_min_depth = 0`.

## Host health (`lsp status`)

`lsp status` reads `--manifest`, else `LSP_STATUS_MANIFEST`, else
`/etc/lsp/status.json` (`nix/status/module.nix` defines the watched units),
prints a table by default, changes nothing, runs no shell, adds no privilege,
unit, or listener, and queries services through wrappers that drop root. A
manifest that cannot be read, parsed, or used exits 1 and names the path and
bad member.

### Health checks, details, and timeouts

`--check` judges systemd unit and timer health, not sync readiness (an
indexing Esplora passes). A daemon is healthy when loaded and active. A check
is healthy when its timer is loaded and active with `LastTriggerUSecMonotonic`
read via `busctl` before the service (avoiding concurrent-trigger races), its
service is loaded and not failed with `Result` `success` or empty, and if
inactive with no queued job then `InactiveEnterTimestampMonotonic` is after
`LastTriggerUSecMonotonic`. That catches `dependency_failed_trigger` (such as
an unmounted backup disk leaving the service `inactive` with `Result=success`)
without reboot false positives for `Persistent=true` timers. It persists
until a run of the service completes (up to a whole backup schedule period);
fixing the cause and running `systemctl start <service>` clears it.

`systemctl` and `busctl` calls have a 5 s timeout (failure, timeout, or bad
output marks the unit unhealthy). Esplora tip height uses a `TcpStream`
HTTP/1.0 `GET` straight to the address in the manifest (proxy-env-immune)
with a 5 s connect timeout and a shared 5 s write-and-read deadline,
accepting only status 200 and failing on a body cut short of
`Content-Length` within the bytes read.

For healthy daemons, `services.<kind>.<net>` reports `bitcoind` (chain,
blocks, headers, IBD), `esplora` (tip height), `rgs` (`update_time.txt` time,
age, freshness `Result`), `vss-server` (pgBackRest status and last backup when
backups are on), and `ldk-server` (node ID, best block height, channel count,
balances). Any fact that cannot be read becomes an `error` string and does
not change `healthy`. As non-root, all units are still judged and facts behind
a group or service user become `error` strings. The report holds no secret,
cookie, or mnemonic.

### Client pairing (`lsp status --pairing`)

`lsp status --pairing` (`tools/lsp-status/src/pairing.rs`) prints copy-pasteable
`KEY=VALUE` endpoints per network (`ESPLORA_URL`, `VSS_URL`, `RGS_URL`,
`LSP_NODE_ID`, `LSP_ADDRESS`, and `LSP_PEER`) for configuring an `ldk-node`
wallet client, omitting disabled services, RGS instances with neither
`http.enable` nor a proxy vhost, networks with no client-facing endpoint, and
unreadable live node IDs. Each endpoint uses the enabled TLS proxy domain when
fronted by `services.lsp.proxy`, falling back to the service's direct `http://`
address (with IPv6 bracketed and wildcard binds mapped to loopback) and, for
`LSP_ADDRESS`, the first `announcementAddresses` entry before the listener
address. `--pairing --json` renders `{healthy, pairing}` as one JSON object.
`--pairing` conflicts with `--prometheus` and never discloses secrets.

### Prometheus exposition

`lsp status --prometheus` (`tools/lsp-status/src/prometheus.rs`) emits
Prometheus 0.0.4 gauges only, writing `# HELP` and `# TYPE` once per family
and escaping `\`, `"`, and newline in label values. A bad manifest writes to
stderr, exits 1, and prints no metrics. Labels are strictly bounded to
`{unit, kind, network, timer}` from the manifest (zero node IDs, peer keys,
error strings, backup labels, or paths). Missing facts and empty families are
omitted (never `0`). `lsp-metrics-collect.service` and its timer are excluded
from `/etc/lsp/status.json` so a failed collector shows as a stale
`lsp_status_scrape_timestamp_seconds`.

Metric families (`1` healthy, `0` unhealthy, and `lsp_bitcoind_ibd` is `1`
during IBD): `lsp_healthy`, `lsp_status_scrape_timestamp_seconds`,
`lsp_unit_healthy{unit,kind,network}` (helper units use `kind="helper"` and
`network=""`), `lsp_check_healthy{unit,timer}`, and `{network}` detail gauges
`lsp_bitcoind_blocks`, `lsp_bitcoind_headers`, `lsp_bitcoind_ibd`,
`lsp_esplora_tip_height`, `lsp_rgs_update_timestamp_seconds`,
`lsp_rgs_age_seconds`, `lsp_vss_backup_status_code`,
`lsp_vss_last_backup_timestamp_seconds` (once a backup exists),
`lsp_ldk_best_block_height`, `lsp_ldk_channels`,
`lsp_ldk_onchain_balance_sats`, `lsp_ldk_spendable_onchain_balance_sats`,
`lsp_ldk_anchor_reserve_sats`, and `lsp_ldk_lightning_balance_sats`.

## Bootstrap state machine (`lsp bootstrap`)

`lsp bootstrap` runs as root and reads `--manifest`, else
`LSP_BOOTSTRAP_MANIFEST`, else `/etc/lsp/bootstrap.json`. `--once` (default)
runs one pass. `--watch` repeats every `--interval` s (default 15, 1 to 3600)
while time or a deposit can clear the pause, exiting immediately on
operator-action pauses. Connection failures exit 1 under `--once` and after
three retries under `--watch`. Changes to `lsp.toml` take effect only after
host rebuild. The peer decides what capacity it accepts (`min_channel_sats` in
`lsp.toml` is build-time only), and `ldk-server-cli` parsing is tied to the
pinned revisions of our fork and upstream.

### Stages and funding math

A pass runs five stages in order and stops at the first pause: `sync`, `seed`,
`channels`, `fund`, and `verify`. `wallet-backend` runs `sync` only, and
`verify` runs on `full-lsp` only.

1. **`sync`.** Passes when `lsp status --json --check` is healthy, `bitcoind`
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

State lives in `/var/lib/lsp-bootstrap/<net>/state.json` (directory `0700`,
file `0600`, atomic temp file, `fsync`, and `rename`) guarded by a `lock`
file. The directory holds no secret. `tools/lsp-bootstrap/src/state.rs`
refuses symlinks for the state directory, `lock`, `state.json`, and the
temporary file.

`lsp bootstrap` connects to the peer before recording `attempting` and running
`open-channel --wait`, so an offline peer is never left attempting
(`tools/lsp-bootstrap/src/state.rs`, `outcome.rs`):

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

Channel-minimum parsing (`tools/lsp-bootstrap/src/rejection.rs`) reads only
peer-sent text (never local errors) for LND, CLN, and LDK wording, parsed
before truncating the stored message to 256 printable characters. The peer
stays blocked while `capacity_sats` is at or below the refused capacity or
below the stated minimum.

A recorded open is never auto-retried. A peer waits for the operator if
blocked, rejected, failed, timed out, unknown, or its channel is gone.
`lsp bootstrap` never closes channels, sends funds except opening declared
peers, or edits service config. `--retry-peer` resets a declared peer from
`attempting`, `blocked_min`, `rejected`, `failed`, or `timed_out` to
`unopened`, and `--reopen-peer` resets an `opened` declared peer with no live
or closing outbound channel to `unopened`. Both apply atomically before the
first pass. Deadlines are 30 s for queries and 90 s for opens.

## Failure modes and untested gaps

- **Up-but-useless services.** `lsp status --check` passes for an active
  daemon with no peers, a lagging index, or an unchecked stale backup.
  Pre-boot missed triggers are unseen, and queued jobs mask prior failures.
- **Unsafe fork downgrade.** Moving `full-lsp` to `private-node` or
  `routing-node` on the same network runs upstream `ldk-server` over our
  fork's state directory. That move is untested and unsafe. Nix refuses
  `[lsps2]`, but evaluates if `[lsps2]` is removed.
- **Unbound P2P listener.** `[bitcoind.p2p] listen = true` without `bind`
  listens on all interfaces.
- **Nix schema error path.** Wrong types and unknown keys report under
  `services.lsp.deployment._settings.<path>`.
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

- Whether `lsp status --check` should fail on service-level facts such as
  Esplora lagging behind `bitcoind`, pending a monitor that defines what it
  can act on.
