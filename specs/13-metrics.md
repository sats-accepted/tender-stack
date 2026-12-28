# Spec 13: Metrics

## Motivation

`lsp status --prometheus` (spec 10) prints metrics and does not listen on any
port. A monitor needs those metrics served, along with the host's own metrics
and the metrics that vss-server and electrs already export.

`services.lsp.metrics` serves them for a Prometheus server that scrapes
the host. It can also run vmagent for a host that must push instead.

Rejected:
- An HTTP listener in `lsp status`. node_exporter's textfile collector already
  serves a file, and it brings the host's metrics with it.
- A Prometheus server on the host. It would keep the history on the machine
  that it is meant to report on.

## Behaviour

`services.lsp.metrics.enable` is off by default, and no profile of spec
09 turns it on. It must fail evaluation without
`services.lsp.status.enable`.

### node_exporter

`lsp-node-exporter.service` must serve `/metrics` on
`nodeExporter.bind:nodeExporter.port` (`127.0.0.1:9100`) as a dynamic
user, with the textfile collector reading `/run/lsp-metrics` and the
`timex` collector off.

No port opens unless `nodeExporter.firewall.interfaces` names the
interface. If `bind` is beyond loopback and `firewall.managed` is set,
evaluation must fail when no interface is named or the NixOS firewall is off.
Evaluation must also fail when interfaces are named with a loopback `bind` or
with `firewall.managed = false`.

### Collection

`lsp-metrics-collect.timer` must run `lsp-metrics-collect.service` when
the timer starts, and every `collectInterval` (`60s`) after that. The
service, as root, must do these steps:

1. Write `lsp status --prometheus` to a temporary file.
2. Make the file mode 0644.
3. Rename it to `/run/lsp-metrics/lsp.prom`, so a reader sees a whole report.

A run that fails must exit non-zero, remove the temporary file, and leave the
last report in place.

### What `lsp status` watches

`lsp status` (spec 10) lists `lsp-node-exporter` as a helper unit, and also
`lsp-vmagent` when it is enabled. It does not list
`lsp-metrics-collect.service` or its timer. The service runs the report,
so a failure of the service itself would make the report unhealthy. A
collection that stopped shows as an old
`lsp_status_scrape_timestamp_seconds`, which the monitor must alert on.

### Esplora

With metrics enabled, each enabled Esplora network must get a
`monitoringPort` (spec 06) by default, which a host may override:

- mainnet 4224
- testnet4 4225
- signet 4226
- mutinynet 4227
- regtest 4228

### vmagent

`vmagent.enable` (off) must run `lsp-vmagent.service` as a dynamic user.
It scrapes these jobs every `scrapeInterval` (`60s`):

- job `node`: node_exporter
- job `vss-server`: each enabled network's `/metrics`
- job `esplora`: each enabled network's monitoring port, unless the host
  set it to `null`

The last two jobs label each target with `network`. vmagent writes to
`vmagent.remoteWrite.url`, which evaluation requires, with
`externalLabels` on every scraped series. A label name outside
`[a-zA-Z_][a-zA-Z0-9_]*` must fail evaluation.

Auth is one of these:

- `bearerTokenFile`
- `basicAuth.username` with `basicAuth.passwordFile`
- none

Evaluation must fail if only half of basic auth is set, if both kinds are set,
or if a secret file is inside the store. The secret files reach vmagent
through `LoadCredential=`. The URL may hold neither userinfo nor a comma.

Samples that are not yet delivered wait in `/var/lib/lsp-vmagent`, mode 0700,
up to `maxDiskUsagePerUrl` (`100MB`, which vmagent raises to 512 MiB). No
backup repository may overlap that directory. vmagent's own HTTP pages are
on `127.0.0.1:listenPort` (8429), and no firewall port opens for them.

## Boundaries

The module owns the exporter, the collection, and the agent. The operator
owns these:

- The server that stores, graphs, and alerts.
- TLS and auth in front of a node_exporter opened beyond loopback.
- A remote endpoint's certificate, which vmagent is expected to check against
  the host's trust store (inferred).

## Failure modes

- A collection fails or hangs past 60 s: the last report stays, and its
  `lsp_status_scrape_timestamp_seconds` ages.
- After a reboot, `/run/lsp-metrics` is empty until the first collection.
- A non-loopback `bind` has an address that is not yet configured: the
  exporter restarts every 5 s, and systemd's start limit does not stop it at
  that rate (inferred).
- The endpoint is unreachable: vmagent buffers the samples, then drops the
  oldest samples past the bound. A lost state directory loses the undelivered
  samples and nothing else.

## Constraints

- `lsp.prom` and `/metrics` include balances and channel counts. Any
  local user can read both, although `lsp status` itself refuses those
  facts to an unprivileged user.
- node_exporter has no TLS or auth here. Beyond loopback it belongs on a
  trusted network.
- vss-server's `/metrics` and electrs' monitoring port answer without
  auth.
- The remote URL, the username, and the external labels are in the
  world-readable store and on vmagent's command line or config.
- There are no clock synchronisation metrics, because `timex` is off.

## Evidence

Checked 2026-12-27 against nixpkgs `d33083e` (`flake.lock`):
node_exporter 1.13.1, VictoriaMetrics 1.158.0, systemd 262.2.

- `node_exporter --help`: `--web.listen-address` (default `:9100`),
  `--collector.textfile.directory`, `--collector.disable-defaults`.
  `--no-collector.timex` follows from `timex` being registered
  `defaultEnabled` (`collector/timex.go:66`).
- The textfile collector reads only names ending `.prom`
  (`collector/textfile.go:212`) and rejects a file with timestamps
  (`:304-305`).
- `timex` calls `adjtimex` (`collector/timex.go:168`). `adjtimex` is in
  systemd's `@clock`, which is in `@privileged`
  (`src/shared/seccomp-util.c:457-461,749-754`). `nix/hardening.nix`
  denies `@privileged`.
- `netdev` uses netlink by default (`collector/netdev_linux.go:29,40-41`),
  and nixpkgs' exporter module allows `AF_NETLINK` for it
  (`exporters/node.nix:55-62`).
- `vmagent --help`: `-promscrape.config`, `-promscrape.config.dryRun`,
  `-promscrape.config.strictParse`, `-httpListenAddr`, `-remoteWrite.url`,
  `-remoteWrite.tmpDataPath`, `-remoteWrite.maxDiskUsagePerURL`,
  `-remoteWrite.bearerTokenFile`, `-remoteWrite.basicAuth.username`,
  `-remoteWrite.basicAuth.passwordFile`. Token and password files are
  re-read every second.
- A bound under `DefaultChunkFileSize`, (32 MiB + 8) * 16 = 536871040
  bytes, is raised to it with a warning
  (`app/vmagent/remotewrite/remotewrite.go:952-956`,
  `lib/persistentqueue/persistentqueue.go:23-26`).
- Array flags split on commas outside quotes and brackets
  (`lib/flagutil/array.go:179-182`).
- `-remoteWrite.url` is hidden from vmagent's own metrics unless
  `-remoteWrite.showURL` is set (`remotewrite.go:76`).
- `global.external_labels` is applied to scrape targets
  (`lib/promscrape/config.go:1000,1029`).
- `tests/metrics-assertions.nix` pins the assertions, types, ports, helper
  units, credentials, and scrape config. It has vmagent parse that config
  under the unit's flags. It runs node_exporter with the unit's flags and only
  the textfile collector. It runs the collection script to success and to
  failure. It does not run systemd.
- `tests/metrics.nix`, a regtest VM test run 2026-12-27, shows these results
  under the units' hardening:
  - The cpu, diskstats, filesystem, meminfo, netdev, and textfile collectors
    succeed.
  - `lsp status` under the collection unit reports bitcoind, Esplora, RGS, and
    LDK Server healthy, and the timer runs it again.
  - vmagent, with only `AF_INET` and `AF_INET6`, resolves the endpoint's host
    name from the hosts file, reads the token from `LoadCredential=`, scrapes
    all three jobs, keeps its state at mode 0700, and resends what a 503
    refused.
  - A second host reaches none of ports 9100, 8429, and 4228.
  - The token is in no unit file, in neither vmagent's command line nor its
    scrape config, and not in the journal.
  - `systemd-analyze security` scores `lsp-node-exporter` 1.4 and
    `lsp-vmagent` 1.2.

## Open questions

- Whether node_exporter needs TLS and auth here. A deployment scraped
  across an untrusted network would settle it.
