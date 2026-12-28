# Spec 04: RGS

## Motivation

The first caller is an ldk-node client whose chain source cannot verify
gossip. ldk-node builds its P2P gossip verifier only over a bitcoind chain
source. On Esplora, it therefore takes the graph unverified, or takes it
from a rapid gossip sync (RGS) server, which verifies each channel against
its own bitcoind.

`nixosModules.rgs` runs `lightningdevkit/rapid-gossip-sync-server` for such
a client. It runs one instance per network: mainnet, mutinynet (a custom
signet), signet and regtest. RGS only writes snapshot files, so by default
the module serves them over HTTP with nginx, at the URL shape the client
asks for.

The default package carries two patches on the fork's branch `lsp`
(`79588567ef50`):
- Upstream PR #109 (`v2-reference-symlink`, `5e9bf58`). Without it, the
  empty delta that a v2 client asks for right after a sync is missing, and
  the client's next poll fails.
- The cached-graph restart catch-up fix (`cached-graph-catchup`, `cedf7f9`).
  Without it, a restart from a populated `network_graph.bin` stalls before
  the snapshotter starts until a peer sends a new `channel_announcement`.

Rejected:
- Sharing VSS's PostgreSQL (spec 01). RGS never deletes, so on mainnet its
  database only grows, and VSS's restarts and version guard would take RGS
  down with it.
- The host's `services.postgresql`, for spec 01's reasons.
- v1 snapshots alone. They carry no node addresses or features, which a
  client needs to reach a BOLT12 introduction node it has no channel with.
- `static-web-server` for serving. Whether it maps `/<timestamp>` to
  `<timestamp>.bin` is unverified. nginx's `try_files` does.
- The host's web server. The module would write another service's
  configuration, and every host would repeat the rewrite.
- `testnet4`. The pinned `rapid-gossip-sync-server` (`7958856`) accepts
  only `mainnet`, `bitcoin`, `testnet`, `signet` and `regtest`, and panics
  on `testnet4`.

## Behaviour

- `services.lsp.rgs.<network>.enable` runs `rgs-<network>.service` and its
  own `rgs-<network>-postgresql.service`. By default
  (`bitcoind.remote = null`), it turns on `services.lsp.bitcoind.<network>`
  with `rest.enable`, and evaluation fails if
  `services.lsp.bitcoind.<network>.prune` is set.
- With `bitcoind.remote` set (`address`, `port`), the module:
  - does not enable local `services.lsp.bitcoind.<network>`
  - drops the `bitcoind-<network>` unit ordering
  - skips the local `prune` assertion
  - sets `BITCOIN_REST_DOMAIN` and `BITCOIN_REST_PORT`

  There is no `user` or `passwordFile` because REST is unauthenticated.
  Evaluation fails if `address` is IPv6 or a wildcard (`0.0.0.0`, `::`).
  The IPv6 rule is inferred from `lightning-block-sync 0.1.0` omitting
  brackets in its HTTP `Host` header, and is untested against bitcoind at
  runtime. The remote bitcoind must run unpruned with REST enabled. REST is
  cleartext HTTP, so use it only over a trusted private link.
- `package` is the build the unit runs (`bin/rapid-gossip-sync-server`). It
  defaults to `packages.rapid-gossip-sync-server`, or builds from the
  host's `pkgs` when `services.lsp.useVersionLockedPkgs` is `false`.
  Runtime helpers (`postgresql_18`, `nginx`, `pgbackrest`, `coreutils`,
  `util-linux`, and `jq`) always come from the host's `pkgs`.
- When `bitcoind.remote` is unset (the default), RGS reads blocks over
  bitcoind's REST on loopback, at the RPC port, to verify each channel
  announcement's funding output.
- RGS takes gossip from `peers`, as `<node id>@<host>:<port>`. Mainnet and
  mutinynet default to the seven nodes each listed under External evidence.
  Signet and regtest have no default and fail evaluation without one.
- RGS waits for five peers or for every attempt to finish. With none
  connected it exits, and systemd restarts it after 30 s.
- Snapshots begin once RGS has taken gossip from a peer and a 5 s window
  brings fewer than 20 new messages. After that, RGS takes one 5 s after
  each multiple of 3 h since the Unix epoch (00:00 UTC, 03:00, …).
- With the default package, a restart from a live `network_graph.bin`
  counts post-pruning cached channels and updates toward catch-up. RGS
  still waits at least two 5 s iterations and drains any backlog below 20
  messages per 5 s. It writes `network_graph.bin` before starting the
  snapshotter. Upstream counts wire-received gossip alone (External
  evidence).
- Each generation writes v1 and v2 snapshots under
  `/var/lib/rgs-<network>/snapshots` and links `symlinks/<timestamp>.bin`
  and `symlinks/v2/<timestamp>.bin`, where `0.bin` is the full graph. With
  the default package, the snapshot's own reference timestamp is linked in
  both; upstream links it in v1 alone (External evidence).
- RGS logs to the journal, except the two lines it writes per 3-hour step
  and per link (`i: …` and `Symlinking: …`). The unit discards them before
  journald's rate limit counts them.
- A v2 snapshot starts with `LDK`, then version 2, then the chain hash of
  the network's genesis block (signet's for mutinynet).
- PostgreSQL follows spec 01's rules for VSS's instance: peer auth on a
  socket under `/run/rgs-<network>-postgresql`, no TCP listener, a private
  network namespace, System V shared memory, and the version guard in
  `/var/lib/rgs-<network>-postgresql/<major>`. RGS connects as role
  `rgs-<network>`, which owns database `rgs-<network>`.
- `backup.*` (default off) backs that cluster up as spec 01 does VSS's,
  under unit and wrapper names from `rgs-<network>-postgresql`. It shares
  the same `type` (`"posix"` or `"s3"`), `encryption`, `s3`,
  `LoadCredential=` (missing secret fails start with `243/CREDENTIALS`),
  root-only wrapper when secrets are configured, and bucket/`path`/stanza
  uniqueness rules. Each network's setting reaches its own cluster alone.
- With `backup.type = "s3"`, the PostgreSQL and backup/check units drop
  `PrivateNetwork`, `IPAddressDeny`, and `InaccessiblePaths`, and allow
  `AF_UNIX`, `AF_INET`, and `AF_INET6`. PostgreSQL remains Unix-socket-only
  with `-c listen_addresses=` and `--auth-host=reject`.
- For `type = "posix"`, a repository may not overlap the state or blocks
  directory of any service this flake runs on the host, nor another
  cluster's repository. That includes `/var/lib/rgs-<network>`, which no
  cluster's user can reach.
- `psql-rgs-<network>` and, with backups on,
  `pgbackrest-rgs-<network>-postgresql` behave as spec 01's
  `psql-vss-<network>` and `pgbackrest-vss-<network>-postgresql`. Root may
  invoke both. `psql` runs as `rgs-<network>` (which owns database
  `rgs-<network>`) and pgBackRest as `rgs-<network>-postgresql`.
- `/var/lib/rgs-<network>` is mode `0750`, owned by `rgs-<network>`, and
  group `rgs-<network>` can read RGS's files in it.
- `rgs-<network>.service` keeps `/run/rgs-<network>` (mode `0750`) with
  `RuntimeDirectoryPreserve=restart`, preserving the directory and its
  mtime across automatic and manual restarts and removing it on a clean
  stop.
- `rgs-<network>-freshness-check.service` (oneshot) and
  `rgs-<network>-freshness-check.timer` (`OnCalendar=hourly`) check that
  `symlinks/v2/0.bin` is non-empty and `symlinks/update_time.txt` is at
  most `freshnessCheck.maxAge` seconds old (default 14,400 s). Evaluation
  fails unless `maxAge` exceeds RGS's 10,800 s snapshot interval.
- The freshness check uses `Requisite=` and `After=` on
  `rgs-<network>.service`, so it fails with `dependency` rather than start
  a stopped RGS, while `OnCalendar=hourly` schedules it on wallclock ticks
  (continuing after a timer-triggered `Requisite=` miss is inferred and
  untested). It runs as a dynamic user in group `rgs-<network>` with
  `PrivateUsers`, `PrivateNetwork`, `IPAddressDeny=any`,
  `RestrictAddressFamilies=none`, and `~@resources`.
- To ride out RGS's delete-and-rename swap, the freshness check retries
  reading both files up to 5 times, 3 s apart (12 s). A malformed timestamp
  or an age above `maxAge` fails immediately. If `update_time.txt` does not
  exist after all retries while `/run/rgs-<network>` does, the check treats
  `now - mtime(/run/rgs-<network>) <= maxAge` as initial-sync grace and
  exits 0.
- With `http.enable` on (default `true`), `rgs-<network>-http.service` runs
  nginx as a dynamic user in group `rgs-<network>`. It serves plain HTTP on
  `bindAddress` (default `127.0.0.1`) and `port` (mainnet 8011, mutinynet
  38011, signet 58011, regtest 18011). `GET /snapshot/v2/<timestamp>`
  answers with `symlinks/v2/<timestamp>.bin`, so a client's server URL is
  `http://<address>:<port>/snapshot/v2`. Every other path, v1 included,
  gets 404. Requests are logged to the journal.
- The module opens `port` on `firewall.interfaces` alone (default none).
- `bindAddress` accepts IPv4 or non-link-local IPv6 addresses, excluding
  IPv4-mapped IPv6 `::ffff:0:0/96` and unscoped link-local `fe80::/10`
  (spec 02 External evidence). The module brackets IPv6 addresses in nginx
  `listen`; `bindAddress = "::"` binds IPv6-only, accepting `[::1]` and
  refusing `127.0.0.1`.
- With `http.enable` on, evaluation fails if:
  - interfaces are named while `bindAddress` is on loopback
  - `bindAddress` is beyond loopback with `firewall.managed` on (default
    `true`) and `networking.firewall.enable` off
  - `firewall.interfaces` is set with `firewall.managed = false`
- With `http.enable = false`, the module omits `rgs-<network>-http.service`,
  its firewall rules, and its listener assertions. `rgs-<network>`, its
  PostgreSQL cluster, `rgs-<network>-freshness-check`, and the `0750`
  group-readable `/var/lib/rgs-<network>` stay active. Evaluation fails if
  `firewall.interfaces` is non-empty while `http.enable` is `false`.
- `/run` (outside each unit's own `RuntimeDirectory`) and `/dev` (including
  `/dev/shm`, `/dev/mqueue` and `/dev/hugepages`) are read-only inside
  every unit, and core dumps are off (`LimitCORE=0`). Privileged `+`
  `ExecStartPre` commands (`makeRepo`) run with `HOME=/var/empty`.
- `rgs-<network>-http`, `rgs-<network>-postgresql`, and its
  `-backup`/`-backup-check` units mask local resolver socket directories
  and `/run/dbus` with `InaccessiblePaths` (spec 01):
  - With `backup.type = "s3"`, PostgreSQL and its backup/check units unmask
    resolver sockets for endpoint DNS and keep `-/run/dbus` masked.
  - `rgs-<network>-http` keeps `AF_INET` and `AF_INET6` without
    `IPAddressDeny`, so resolver masking blocks only Unix-socket resolvers
    and D-Bus on it; direct IP DNS remains reachable on the network.
  - `rgs-<network>` is not masked because it resolves peers.
  - `rgs-<network>-freshness-check` is not masked because it already denies
    `AF_UNIX`.

## Failure modes

- No peer connects. RGS exits and restarts every 30 s. No snapshot is
  written, and old ones stay.
- PostgreSQL stops or restarts. RGS's connection task panics with
  `"connection error"`, RGS aborts, and systemd restarts it every 30 s
  until PostgreSQL is back. RGS then waits for peers and gossip again
  before its next snapshot.
- A crash while RGS rewrites `network_graph.bin` (every 10 min, in place)
  loses that cache. RGS starts from an empty graph and refills it from
  peers. The database is kept.
- Every 3 h, between deleting the old `snapshots` and `symlinks` and
  renaming the new ones, a request gets 404.
- nginx stops. Requests fail until systemd restarts it 30 s later, and RGS
  keeps writing. A `bindAddress` not yet configured at boot fails the same
  way (inferred, untested).
- `package` lacks PR #109. A v2 client asking for the latest snapshot's
  reference timestamp gets 404 until the next generation links that
  timestamp as a 3-hour step, so hourly polls fail for up to 3 h after each
  generation and the client keeps its existing graph (inferred, untested).
- `package` lacks the cached-graph restart fix. Restarting RGS with a
  populated `network_graph.bin` stalls before the snapshotter starts until
  a peer sends a new `channel_announcement`. nginx keeps serving stale
  snapshots with HTTP 200, and `rgs-<network>-freshness-check.service`
  fails once `update_time.txt` ages past `freshnessCheck.maxAge` (inferred
  from upstream `3980d6e`, untested).
- The state is lost. RGS resyncs from peers. Clients see the full graph
  again only once RGS writes its first snapshot.
- Remote bitcoind REST is unreachable, or returns HTTP 404/403 because REST
  is off. Channel verification fails, or RGS exits and systemd restarts it
  every 30 s (inferred, untested). Unreachable includes at boot before the
  network is up, since remote units drop local `bitcoind-<network>`
  ordering without adding `network-online.target`.
- RGS stops publishing new snapshots while remaining active.
  `rgs-<network>-freshness-check.service` fails once
  `symlinks/update_time.txt` ages past `freshnessCheck.maxAge`.
- Untested gap: timer-triggered `Requisite=` misses on
  `rgs-<network>-freshness-check.timer` when `rgs-<network>` is stopped
  have no VM test; rescheduling is inferred from `systemd.timer(5)`.
- `psql-rgs-<network>` and `pgbackrest-rgs-<network>-postgresql` share
  spec 01's PostgreSQL wrapper implementation, but are not directly
  exercised in an RGS VM test.

## Boundaries & constraints

The module owns RGS, its PostgreSQL instance and their state. It does not
own:
- bitcoind beyond enabling it with REST when `bitcoind.remote` is unset.
  Its blocks may sit on a slow disk, which slows only RGS's first sync.
- the build a deployment sets as `package`. The module writes the same
  environment for any build and checks nothing of it.
- the gossip peers. They are public nodes that may go away or stop
  answering.
- pruning. RGS keeps every update it has seen.
- who reads bitcoind's REST when `bitcoind.remote` is unset. Spec 02 lets
  every local user and every `rpc.allowFrom` source read it without
  credentials.
- backups beyond spec 01's. The graph comes back from peers, so the module
  leaves `backup.enable` off. Turning it on lets a host restore instead of
  resyncing, at the cost of `retention` full copies of an unpruned database
  plus WAL archived every `archiveTimeout` while gossip arrives.
- TLS. Snapshots are served in plain HTTP.
- serving snapshots when `http.enable` is `false`. The host or an external
  reverse proxy owns serving `/var/lib/rgs-<network>/symlinks`, reading it
  via group `rgs-<network>`, and mapping `/snapshot/v2/<timestamp>` to
  `symlinks/v2/<timestamp>.bin`.

The module assumes peers send the two-week backlog. LDK asks only the first
five connections for it, and an eclair node does not answer.

Constraints:
- RGS strips node signatures from public gossip, so a client trusts the
  server's verification. Over plain HTTP the client also trusts the path,
  so `firewall.interfaces` must name trusted links only.
- The database grows without bound (External evidence). On mainnet it needs
  disk headroom and monitoring.
- Unfiltered, each generation logs three lines per 3-hour step since 2022
  (~43,100 lines at `info` on 2026-12-02, +24/day), exceeding journald's
  default 10,000 per 30 s limit and causing journald to drop warnings too.
  The unit's log filter matches upstream's wording; if upstream rewords
  those lines, they return and hit journald's rate limit again.
- Every generation deletes and recreates
  `2 × ((t − 1,640,995,200) / 10,800 + 1)` symlinks (28,744 at 2026-12-02
  09:00 UTC, +16/day). Every target except the two dummies exceeds ext4's
  60-byte fast-symlink limit, taking one 4 KiB block each (~112 MiB per
  network then, +~23 MiB/year; inferred to be freed and reallocated each
  generation).
- Default HTTP ports 38011 (`mutinynet`) and 58011 (`signet`) fall inside
  Linux's default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). Hosts should either reserve them in
  `net.ipv4.ip_local_reserved_ports` or override `port`.

## External evidence

### rapid-gossip-sync-server (`79588567ef50`, fork branch `lsp`)

Fork branch `lsp` carries PR #109 (`5e9bf58`) and cached-graph catch-up
(`cedf7f9`) on top of upstream `3980d6e` (2026-09-15).

- Supported networks: `bitcoin`, `mainnet`, `testnet`, `signet`, `regtest`;
  anything else (including `testnet4`) panics with `"Invalid network"` and
  exits 134 (`panic = "abort"`, `src/config.rs:55-64`, `Cargo.toml:26`,
  checked 2026-12-25).
- PR #109 (`5e9bf58`, open/unmerged upstream as of 2026-12-13): upstream
  `3980d6e` links the reference timestamp dummy only in v1
  (`src/snapshot.rs:147-150`) and earlier 3-hour steps in both (`:160-199`);
  PR #109 links the reference timestamp in v2 as well (`src/snapshot.rs:151`).
- Cached-graph restart catch-up (`cedf7f9`, checked 2026-12-25):
  - Upstream `3980d6e` (`src/downloader.rs:64,101`, `src/tracking.rs:123`)
    increments `router.counter` only on wire messages and requires
    `previous_announcement_count > 0 && previous_update_count > 0 && counter.channel_updates > 1`.
  - `79588567ef50` reads `network_graph.bin`, calls
    `remove_stale_channels_and_tracking()` before counting
    `CachedGossipCounts`, combines wire and cached counts via
    `saturating_add` in `is_caught_up` (requiring `iteration > 1`,
    `new_message_count < 20`, `announcements > 0`, `previous_updates > 0`,
    `current_updates > 1`), persists `network_graph.bin` via
    `spawn_blocking(...).await` after `Initial sync complete!` and before
    starting `Snapshotter`, and runs the 10-minute cache loop with
    `interval_at(now + 10 min, 10 min)` (`src/lib.rs:81-87,124-151,156-183,187-201`,
    `src/tracking.rs:25-44,145-152,175-177,191-194,233-301`).
- Chain hash uses `ChainHash::using_genesis_block` (`src/lib.rs:243`,
  `src/serialization.rs:132`, checked 2026-11-29).
- Configuration & storage (checked 2026-11-29):
  - `RAPID_GOSSIP_SYNC_SERVER_CACHES_PATH` is lowercased (`src/config.rs:85`).
  - Database host/user/name come from env, password only if set
    (`src/config.rs:89-106`, `src/lib.rs:205`); `tokio-postgres 0.7.5`
    treats a host starting with `/` as a Unix socket directory, plain
    connection (`tokio-postgres` `src/config.rs:274-284`); a lost
    connection panics with `"connection error"` (`src/lib.rs:209`).
  - REST verification fetches `blockhashbyheight/<height>.bin` then full
    block using `BITCOIN_REST_DOMAIN`, `_PORT`, `_PATH`
    (`src/verifier.rs:85-103`, `src/config.rs:109-117`, checked 2026-12-25).
  - Default `LN_PEERS` is one node (`src/config.rs:375`); warns on <= 5
    peers (`src/tracking.rs:96-97`), waits for 5 connections or all attempts
    (`src/config.rs:43`, `src/tracking.rs:100-118`), and panics with none
    (`src/tracking.rs:119-120`).
- Snapshots and logging (checked 2026-11-29, 2026-12-02, 2026-12-25):
  - Interval is multiples of 10,800 s; reference timestamp rounds down, next
    generation waits for next multiple + 5 s (`src/config.rs:25,46-52`,
    `src/snapshot.rs:46,55-60,75`).
  - Links every 3-hour step since 2022-01-01 per version, logging each step
    and link (`src/snapshot.rs:160,166,194,208`). Link targets are
    `../snapshots/` or `../../snapshots/v2/` plus
    `snapshot__calculated-at:<ts>__range:<scope>-scope__previous-sync:<ts>.lngossip`
    (>= 101 bytes); reference dummy is `empty_delta.lngossip`
    (`src/snapshot.rs:70,95,127,139,153,198`).
  - Writes `symlinks_pending/update_time.txt` (Unix epoch seconds) right
    before deleting `snapshots/` and `symlinks/` and renaming pending dirs
    into place (`src/snapshot.rs:213-224`).
  - `network_graph.bin` is truncated and written in place every 10 min
    (`src/lib.rs:171-172,190-194`).
  - Log line format: `<level> [<module> : <file>, <line>] <message>`
    (`src/types.rs:38`).
  - No `DELETE` statements exist outside tests (`grep -rn DELETE src`). One
    mainnet operator reported 67,409,921 `channel_updates` rows (issue #104,
    2025-11-12; inferred 20–25 GB from schema).
  - No HTTP server in crate (`README.md:8-28` demos `python3 -m http.server 8011`).

### ldk-node (`179b4b26`), rust-lightning (`d7a98064`), LDK (`0.1.7`), and lightning-block-sync (`0.1.0`)

- ldk-node builds P2P gossip verification from `chain_source.as_utxo_source()`
  (`src/gossip.rs:40-44`), which is `Some` only for bitcoind
  (`src/chain/mod.rs:288-295`, checked 2026-11-29).
- ldk-node's RGS client polls `{server_url}/{timestamp}` (`0` on fresh
  graph) hourly, with a 5 s timeout and 15 MiB cap (`src/gossip.rs:79-84`,
  `src/builder.rs:2306-2307`, `src/config.rs:125,144,147`, checked
  2026-11-29).
- `lightning-rapid-gossip-sync` reads v1 and v2, reads node details only
  from v2, and rejects mismatched chain hashes
  (`lightning-rapid-gossip-sync/src/processing.rs:74-89`, checked
  2026-11-29).
- LDK 0.1.7 requests a gossip backlog only from its first five connections
  (`lightning/src/routing/gossip.rs:366-368`, checked 2026-11-29).
- `lightning-block-sync 0.1.0` (`src/http.rs:87-93,134-140`,
  `src/rest.rs:35`, checked 2026-12-25) formats `Host: {host}:{port}`
  without IPv6 brackets while `ToSocketAddrs` rejects brackets, so
  `bitcoind.remote.address` rejects IPv6 (inferred, untested at runtime).

### eclair

- Answers `gossip_timestamp_filter` without a gossip backlog (`eclair#2243`,
  checked 2026-11-29).

### BIP 325

- Genesis Block and Message Start (checked 2026-11-29): "The genesis block
  is the same for all signet networks."

### Default gossip peers (checked 2026-12-02)

Seven peers per network (RGS warns at <= 5 and waits for 5 connections, so
two spares avoid startup stalls). A TCP connect confirms socket
reachability only, not Lightning handshake or gossip backlog.
- Mainnet (from `1ml.com/node?order=channelcount&json=true`, the first
  seven by channel count among top 30 IPv4 nodes accepting TCP connect
  within 6 s, announced in last 30 days, one per host/operator, excluding
  eclair/ACINQ): Kraken (498), block-iad-1 (443), LNBiG [Hub-1] (412),
  CoinGate (379), okx (280), `02a98e8c` (alias `ed528ad49bedd1f7a638a`,
  265), Strike (246).
- Mutinynet (from `mutinynet.com/api/v1/lightning/nodes/rankings/connectivity`,
  the first seven by channel count among top 30 clearnet nodes accepting
  TCP connect within 6 s, one per host): Faucet LND (463), `035a4e76`
  (24), yellowcard-collection-test (23), cumulo-mutinynet (19),
  arc-remote-signing-node (11), Megalith LSP MutinyNet (10),
  playground-bridge-mutinynet (9).

### systemd (260/262)

- `journald.conf(5)` (`RateLimitIntervalSec=`): drops a service's messages
  past 10,000 in 30 s by default (scaled by free disk space).
  `LogFilterPatterns=` (`systemd.exec(5)`, systemd 253+) discards matching
  `~` patterns, and was observed in a VM to do so before rate limiting
  (checked 2026-12-02 on systemd 260).
- Checked 2026-12-25 on systemd 262:
  - `RuntimeDirectoryPreserve=restart` (`systemd.exec(5)`) keeps
    `RuntimeDirectory=` across automatic and manual restarts and removes it
    on stop; `RestrictAddressFamilies=none` denies all socket families.
  - `Requisite=` (`systemd.unit(5)`) fails immediately without starting the
    target unit when inactive.
  - `OnCalendar=` (`systemd.timer(5)`) schedules wallclock ticks, unlike
    `OnUnitActiveSec=`; continuing after a `Requisite=` miss is inferred
    and untested.

### ext4

- Stores symlink targets in the inode only if shorter than 60 bytes,
  otherwise in data blocks (`Documentation/filesystems/ext4/ifork.rst`,
  linux `693c2e04e3f1`, checked 2026-12-02).

## Open questions

- Mainnet's memory, database size and growth, and the time to the first
  snapshot are unmeasured. Mutinynet's long-term database growth is
  unmeasured.
- Whether the default peers send a full graph, or RGS needs others.
- Pruning, once the growth rate is known.
- Mutinynet's archived WAL a day, read from its pgBackRest repository.
