# Spec 10: Status

## Motivation

An operator of a host running these services otherwise asks each unit,
timer and program in turn whether it is well, and a failed backup or a
timer whose job never ran shows nowhere unless asked for. `lsp-status`
asks them all, and `--check` answers a monitor with an exit code.

Rejected: alerting from the units (`OnFailure=`) and a metrics exporter,
until something consumes them.

## Behaviour

`services.lsp.status.enable` (default off; on by default under spec 09's
`privateNode`, `routingNode`, `walletBackend` and `fullLsp`) must install
`lsp-status`. The command reads a manifest, written at build time, of what
the configuration enables:

- the daemons `bitcoind-<net>`, `esplora-<net>`, `fulcrum-<net>`,
  `vss-server-<net>`, `vss-<net>-postgresql`, `rgs-<net>`,
  `rgs-<net>-postgresql`, `rgs-<net>-http` (with `http.enable`),
  `ldk-server-<net>` and `nginx` (with `services.lsp.proxy.enable`);
- the checks, each a oneshot service with its timer:
  `<cluster>-backup` and `<cluster>-backup-check` for each cluster with
  backups, and `rgs-<net>-freshness-check`.

It prints a table, or with `--json` one object: `healthy`, `units`,
`checks` and `services`. Each unit and check carries `healthy`, `reason`
(null when healthy) and systemd's `LoadState`, `ActiveState`, `SubState`
and `Result`. It changes nothing, and without `--check` it exits 0
whatever it finds. Any other argument exits 2.

### `--check`

`--check` must exit 0 only when every daemon and check is healthy, and 1
otherwise. It measures units and timers, not whether a service is ready:
an Esplora still indexing is active, so it passes.

A daemon is healthy when its unit is loaded and active. A check is
healthy when:

- its timer is loaded and active, and systemd answers for the timer's
  last trigger (`LastTriggerUSecMonotonic`), read before the service so
  that a trigger between the two reads is not taken for a failed one;
- its service is loaded, not failed, with `Result` `success` or empty;
- and, when the service is inactive with no job queued, it has been
  inactive since after the last trigger.

A `systemctl` or `busctl` that fails or takes more than 5 s makes the
unit it asked about unhealthy.

The last rule catches a trigger whose job failed on a dependency, a
backup disk that did not mount, say: systemd leaves the service
`inactive` with `Result=success`. The reason is
`dependency_failed_trigger`. It stays until a run of the service
completes, so up to an hour for a check and a whole schedule period for
a backup; after fixing the cause, `systemctl start <service>` clears it.
The times compared are monotonic, so a `Persistent=true` timer's
last run before a reboot does not count against the new boot.

### Details

For each daemon that is healthy, `services.<kind>.<net>` reports:

- `bitcoind`: chain, blocks, headers and initial block download;
- `esplora`: the tip height, over its local HTTP API;
- `rgs`: the time and age of `update_time.txt`;
- `vss-server`: pgBackRest's status and last backup, with backups on;
- `ldk-server`: the node id, best block height, channel count and
  balances.

`rgs` also reports the freshness check's `Result`. A fact that cannot be
read is an `error` string in its place and does not change `healthy`. Run
as a user other than root, the command still judges every unit; facts
behind a group or a service's user are errors. The report holds no
secret, cookie or mnemonic.

## Boundaries

The module owns the command and its manifest. It reads through the
wrappers of specs 01, 02 and 05, which drop root to each service's user,
and adds no privilege, unit or listener. Running it on a schedule and
acting on its exit code are the host's.

The manifest names the wrappers under `/run/current-system/sw/bin`, so
it reports on the running system.

## Failure modes

- A service that is up and useless (no peers, an index behind, a stale
  backup that no check has run against) passes `--check`.
- A missed trigger before the current boot is not seen: the trigger time
  is per boot.
- A queued job hides the last trigger's failure until the job ends.

## Constraints

- Python's standard library alone, run isolated (`-I`), with no shell
  and no proxy from the environment.

## Evidence

Checked 2026-12-26.

- `LastTriggerUSecMonotonic` is a property of
  `org.freedesktop.systemd1.Timer`, in microseconds
  (`org.freedesktop.systemd1(5)`, Timer Unit Objects). `systemctl show`
  prints it as a time span, so the command reads it with `busctl`.
- `tests/status.nix`, on `fullLsp` on regtest with `backupDir` on its own
  disk, verifies: `--check` exits 0 after the backup check's timer fires,
  with each detail but `rgs`'s; a stopped `vss-regtest-postgresql` under a
  running `vss-server-regtest` exits 1; a failed backup check exits 1; a
  timer firing while the backup disk cannot mount leaves PostgreSQL and
  the timer active and the service `inactive` with `Result=success`,
  exits 1 with `dependency_failed_trigger`, stays so after the mount
  returns, and clears when the service runs; and `nobody` gets a report
  with errors in place of facts and no cookie, RPC password or mnemonic.
- `tests/status-assertions.nix` pins the manifest, and each verdict
  against canned `systemctl` and `busctl` answers, a `busctl` failure and
  a queued job among them. No VM test runs `rgs` or `nginx` under the
  command.

## Open questions

- Whether `--check` should fail on a fact, an Esplora tip behind
  bitcoind's, say: that needs a monitor that says what it can act on.
