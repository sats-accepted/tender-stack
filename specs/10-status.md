# Spec 10: Status

## Motivation

Without `lsp status`, an operator of a host that runs these services has to
ask each unit, timer, and program in turn whether it is well. A failed
backup, or a timer whose job never ran, shows nowhere unless the operator
asks for it. `lsp status` asks them all, and `--check` answers a monitor
with an exit code.

`--prometheus` prints the report as metrics, which spec 13 serves. The
command itself starts nothing and listens nowhere.

Rejected: alerting from the units (`OnFailure=`), until something
consumes it.

## Behaviour

`services.lsp.status.enable` (default off, on by default under spec 09's
`privateNode`, `routingNode`, `walletBackend`, and `fullLsp`) must install
`lsp` (spec 11) and write `/etc/lsp/status.json`, a manifest of what the
configuration enables. `lsp status` reads the manifest named by
`--manifest`, else by `LSP_STATUS_MANIFEST`, else that file. It lists:

- the daemons `bitcoind-<net>`, `esplora-<net>`, `fulcrum-<net>`,
  `vss-server-<net>`, `vss-<net>-postgresql`, `rgs-<net>`,
  `rgs-<net>-postgresql`, `rgs-<net>-http` (with `http.enable`),
  `ldk-server-<net>`, `nginx` (with `services.lsp.proxy.enable`),
  `lsp-node-exporter` (with `services.lsp.metrics.enable`), and
  `lsp-vmagent` (with its `vmagent.enable` too).
- the checks, each a oneshot service with its timer:
  `<cluster>-backup` and `<cluster>-backup-check` for each cluster with
  backups, and `rgs-<net>-freshness-check`.

It does not list spec 13's `lsp-metrics-collect.service` or its timer.
That service runs this command, so its own failure would make the report
unhealthy. A collection that stopped shows as an old
`lsp_status_scrape_timestamp_seconds`.

The command prints a table by default, metrics with `--prometheus` (below),
or one JSON object with `--json`. The object has `healthy`, `units`,
`checks`, and `services`. Each unit and check has `healthy`, `reason`
(null when healthy), and systemd's `LoadState`, `ActiveState`, `SubState`,
and `Result`. The command changes nothing. Without `--check`, it exits 0
whatever it finds in a manifest it can use. A manifest that it cannot read,
parse, or use makes it exit 1 and name the path and, for a bad member, the
member. With `--json`, that error is an object with `ok: false` and
`error_kind: "manifest"`. A command line that it cannot read exits 2. One
with both `--json` and `--prometheus` is such a command line.

### `--check`

`--check` must exit 0 only when every daemon and check is healthy, and 1
otherwise. It measures units and timers, not whether a service is ready.
An Esplora that is still indexing is active, so it passes.

A daemon is healthy when its unit is loaded and active. A check is
healthy when:

- its timer is loaded and active, and systemd answers for the timer's
  last trigger (`LastTriggerUSecMonotonic`). The command reads the trigger
  before the service, so that a trigger between the two reads is not taken
  for a failed one.
- its service is loaded and not failed, with `Result` `success` or empty.
- when the service is inactive with no job queued, it has been inactive
  since after the last trigger.

A `systemctl` or `busctl` that fails, takes more than 5 s, or gives an
answer that cannot be read makes the unit it asked about unhealthy.

The last rule catches a trigger whose job failed on a dependency, for
example a backup disk that did not mount. systemd then leaves the service
`inactive` with `Result=success`. The reason is
`dependency_failed_trigger`. It stays until a run of the service
completes, so up to an hour for a check and a whole schedule period for
a backup. After you fix the cause, `systemctl start <service>` clears it.
The times compared are monotonic, so a `Persistent=true` timer's last run
before a reboot does not count against the new boot.

### `--prometheus`

`lsp status --prometheus` must print Prometheus text exposition 0.0.4.
It prints gauges only, with each family's `# HELP` and `# TYPE` once ahead
of its series, and it escapes `\`, `"`, and newline in label values.
`--check` sets the exit code the same way as without `--prometheus`. The
command reports a manifest it cannot use on standard error, exits 1, and
prints no metrics.

The labels must be `unit`, `kind`, `network`, and `timer` only. The
manifest bounds their values. No node id, peer key, error text, backup
label, or path is written.

The metrics are:

- `lsp_healthy`, and `lsp_status_scrape_timestamp_seconds`, the Unix
  time of collection.
- `lsp_unit_healthy{unit,kind,network}`, where a helper unit has
  `kind="helper"` and `network=""`.
- `lsp_check_healthy{unit,timer}`.
- With `{network}`, from the details below:
  - `lsp_bitcoind_blocks`, `lsp_bitcoind_headers`, `lsp_bitcoind_ibd`.
  - `lsp_esplora_tip_height`.
  - `lsp_rgs_update_timestamp_seconds`, `lsp_rgs_age_seconds`.
  - `lsp_vss_backup_status_code`, and
    `lsp_vss_last_backup_timestamp_seconds` once there is a backup.
  - `lsp_ldk_best_block_height`, `lsp_ldk_channels`,
    `lsp_ldk_onchain_balance_sats`,
    `lsp_ldk_spendable_onchain_balance_sats`,
    `lsp_ldk_anchor_reserve_sats`, `lsp_ldk_lightning_balance_sats`.

`lsp_healthy`, `lsp_unit_healthy`, and `lsp_check_healthy` are `1` when
healthy and `0` otherwise. `lsp_bitcoind_ibd` is `1` during initial block
download. A fact that was not read, because the service is stopped or the
read failed, has no series. It is never a `0`. A family with no series is
left out.

### Details

For each daemon that is healthy, `services.<kind>.<net>` reports:

- `bitcoind`: chain, blocks, headers, and initial block download.
- `esplora`: the tip height, over its local HTTP API.
- `rgs`: the time and age of `update_time.txt`.
- `vss-server`: pgBackRest's status and last backup, with backups on.
- `ldk-server`: the node id, best block height, channel count, and
  balances.

`rgs` also reports the freshness check's `Result`. A fact that cannot be
read is replaced by an `error` string and does not change `healthy`. When
run as a user other than root, the command still judges every unit. Facts
behind a group or a service's user are errors. The report holds no secret,
cookie, or mnemonic.

The command reads the tip height with an HTTP/1.0 `GET` over a TCP
connection straight to the address in the manifest, so no proxy from the
environment applies. Connecting has 5 s. Sending the request and reading
the answer share a second 5 s deadline. The command accepts only status
200. A body cut short of its `Content-Length` within the bytes read is an
error.

## Boundaries

The module owns the command and its manifest. It reads through the
wrappers of specs 01, 02, and 05, which drop root to each service's user,
and adds no privilege, unit, or listener. Running the command on a schedule
and acting on its exit code are the host's job.

The activated system owns `/etc/lsp/status.json`, and the manifest names
the wrappers under `/run/current-system/sw/bin`, so the command reports on
the running system.

## Failure modes

- A service that is up and useless passes `--check`. Examples are a
  service with no peers, an index that is behind, or a stale backup that no
  check has run against.
- A missed trigger before the current boot is not seen, because the trigger
  time is per boot.
- A queued job hides the last trigger's failure until the job ends.

## Constraints

- The `lsp-status` crate has no dependency outside `tools/`, runs no
  shell, and uses no proxy from the environment.

## Evidence

Checked 2026-12-27.

- `LastTriggerUSecMonotonic` is a property of
  `org.freedesktop.systemd1.Timer`, in microseconds
  (`org.freedesktop.systemd1(5)`, Timer Unit Objects). `systemctl show`
  prints it as a time span, so the command reads it with `busctl`.
- The text format 0.0.4 allows one `HELP` and one `TYPE` line per metric
  name, wants a metric's lines in one group and the last line ended with a
  line feed, and escapes backslash, double quote, and line feed in label
  values
  (<https://prometheus.io/docs/instrumenting/exposition_formats/>).
  `promtool check metrics` 3.16.0 accepted the command's output over
  stand-ins for the host's commands, with unit, check, and bitcoind
  series.
- `tests/status.nix`, on `fullLsp` on regtest with `backupDir` on its own
  disk, verifies:
  - `--check` exits 0 after the backup check's timer fires, with each
    detail but `rgs`'s.
  - A stopped `vss-regtest-postgresql` under a running
    `vss-server-regtest` exits 1.
  - A failed backup check exits 1.
  - A timer that fires while the backup disk cannot mount leaves
    PostgreSQL and the timer active and the service `inactive` with
    `Result=success`. The command exits 1 with
    `dependency_failed_trigger`, stays so after the mount returns, and
    clears when the service runs.
  - `nobody` gets a report with errors in place of facts and no cookie, RPC
    password, or mnemonic.
- The unit tests of `tools/lsp-status` cover each verdict against canned
  `systemctl` and `busctl` answers, a `busctl` failure and a queued job
  among them, and the HTTP probe against a local listener.
- `tests/status-assertions.nix` pins the manifest Nix writes and has the
  built command read it. No VM test runs `rgs` or `nginx` under the
  command.

## Open questions

- Whether `--check` should fail on a fact, for example an Esplora tip behind
  bitcoind's. That needs a monitor that says what it can act on.
