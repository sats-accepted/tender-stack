# Spec 04: RGS

## Motivation

The first caller is an ldk-node client whose chain source cannot verify
gossip. ldk-node builds its P2P gossip verifier only over a bitcoind chain
source. On Esplora, it therefore takes the graph unverified, or takes it
from a rapid gossip sync (RGS) server, which verifies each channel against
its own bitcoind.

`nixosModules.rgs` runs lightningdevkit/rapid-gossip-sync-server for such a
client. It runs one instance per network: mainnet, mutinynet (a custom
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
- static-web-server for serving. Whether it maps `/<timestamp>` to
  `<timestamp>.bin` is unverified. nginx's `try_files` does, and the test
  pins it.
- The host's web server. The module would write another service's
  configuration, and every host would repeat the rewrite.
- `testnet4`. The pinned `rapid-gossip-sync-server` (`7958856`) accepts only
  `mainnet`, `bitcoin`, `testnet`, `signet` and `regtest`, and panics on
  `testnet4`.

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
  Evaluation fails if `address` is IPv6 or a wildcard (`0.0.0.0`, `::`). The
  IPv6 rule is inferred from `lightning-block-sync 0.1.0` omitting brackets
  in its HTTP `Host` header, and is untested against bitcoind at runtime.
  The remote bitcoind must run unpruned with REST enabled. REST is cleartext
  HTTP, so use it only over a trusted private link.
- `package` is the build the unit runs, as its
  `bin/rapid-gossip-sync-server`. It defaults to
  `packages.rapid-gossip-sync-server`, or is built from the host's `pkgs`
  when `services.lsp.useVersionLockedPkgs` is `false`. Runtime helpers
  (`postgresql_18`, `nginx`, `pgbackrest`, `coreutils`, `util-linux`, and
  `jq`) always come from the host's `pkgs`.
- When `bitcoind.remote` is unset (the default), RGS reads blocks over
  bitcoind's REST on loopback, at the RPC port, to verify each channel
  announcement's funding output.
- RGS takes gossip from `peers`, as `<node id>@<host>:<port>`. Mainnet and
  mutinynet default to the seven nodes each in Evidence. Signet and regtest
  have no default and fail evaluation without one.
- RGS waits for five peers or for every attempt to finish. With none
  connected it exits, and systemd restarts it after 30 s.
- Snapshots begin once RGS has taken gossip from a peer and a 5 s window
  brings fewer than 20 new messages. After that, RGS takes one 5 s after
  each multiple of 3 h since the Unix epoch (00:00 UTC, 03:00, …).
- With the default package, a restart from a live `network_graph.bin` counts
  post-pruning cached channels and updates toward catch-up. RGS still waits
  at least two 5 s iterations and drains any backlog below 20 messages per
  5 s. It writes `network_graph.bin` before it starts the snapshotter.
  Upstream counts wire-received gossip alone (Evidence).
- Each generation writes v1 and v2 snapshots under
  `/var/lib/rgs-<network>/snapshots` and links `symlinks/<timestamp>.bin`
  and `symlinks/v2/<timestamp>.bin`, where `0.bin` is the full graph. With
  the default package, the snapshot's own reference timestamp is linked in
  both. Upstream links it in v1 alone (Evidence).
- RGS logs to the journal, except the two lines it writes per 3-hour step
  and per link (`i: …` and `Symlinking: …`). The unit discards them before
  journald's rate limit counts them.
- A v2 snapshot starts with `LDK`, then version 2, then the chain hash of
  the network's genesis block. For mutinynet, that is signet's.
- PostgreSQL follows spec 01's rules for VSS's instance: peer auth on a
  socket under `/run/rgs-<network>-postgresql`, no TCP listener, a private
  network namespace, System V shared memory, and the version guard in
  `/var/lib/rgs-<network>-postgresql/<major>`. RGS connects as role
  `rgs-<network>`, which owns database `rgs-<network>`.
- `backup.*` (default off) backs that cluster up as spec 01 does VSS's,
  under unit and wrapper names from `rgs-<network>-postgresql`. It has the
  same:
  - `type` (`"posix"` or `"s3"`), `encryption`, and `s3`
  - `LoadCredential=`, where a missing secret fails the start with status
    `243/CREDENTIALS`
  - root-only wrapper when secrets are configured
  - bucket, `path`, and stanza uniqueness rules

  Each network's setting reaches its own cluster alone.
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
  invoke both. `psql` runs as `rgs-<network>` and pgBackRest as
  `rgs-<network>-postgresql`. `rgs-<network>` owns the database
  `rgs-<network>`, so `psql-rgs-<network>` reads and writes it.
- `/var/lib/rgs-<network>` is mode 0750, owned by `rgs-<network>`, and group
  `rgs-<network>` can read RGS's files in it.
- `rgs-<network>.service` keeps `/run/rgs-<network>` (mode 0750) with
  `RuntimeDirectoryPreserve=restart`. systemd therefore keeps the directory
  and its mtime across automatic and manual restarts, and removes it on a
  clean stop.
- `rgs-<network>-freshness-check.service` (oneshot) and
  `rgs-<network>-freshness-check.timer` (`OnCalendar=hourly`) check that
  `symlinks/v2/0.bin` is non-empty and `symlinks/update_time.txt` is at most
  `freshnessCheck.maxAge` seconds old. The default is 14,400 s. Evaluation
  fails unless it exceeds RGS's 10,800 s snapshot interval.
- The check uses `Requisite=` and `After=` on `rgs-<network>.service`, so it
  fails with `dependency` rather than start a stopped RGS.
  `OnCalendar=hourly` keeps the timer scheduled. Manual start dependency
  rejection and a scheduled `NextElapseUSecRealtime` are VM-tested.
  Rescheduling after a timer-triggered skipped tick is inferred from
  `systemd.timer(5)`.
- The check runs as a dynamic user in group `rgs-<network>` with
  `PrivateUsers`, `PrivateNetwork`, `IPAddressDeny=any`,
  `RestrictAddressFamilies=none`, and `~@resources`.
- To ride out RGS's delete-and-rename swap, the check retries reading both
  files up to 5 times, 3 s apart (12 s). A malformed timestamp or an age
  above `maxAge` fails immediately. If `update_time.txt` does not exist after
  all retries while `/run/rgs-<network>` does, the check treats
  `now - mtime(/run/rgs-<network>) <= maxAge` as initial-sync grace and
  exits 0.
- With `http.enable` on (default `true`), `rgs-<network>-http.service` runs
  nginx as a dynamic user in group `rgs-<network>`. It serves plain HTTP on
  `bindAddress` (default 127.0.0.1) and `port` (mainnet 8011, mutinynet
  38011, signet 58011, regtest 18011). `GET /snapshot/v2/<timestamp>`
  answers with `symlinks/v2/<timestamp>.bin`, so a client's server URL is
  `http://<address>:<port>/snapshot/v2`. Every other path, v1 included, gets
  404. Requests are logged to the journal.
- The module opens `port` on `firewall.interfaces` alone (default none).
- `bindAddress` accepts IPv4 or non-link-local IPv6 addresses. It excludes
  IPv4-mapped IPv6 `::ffff:0:0/96` and unscoped link-local `fe80::/10` (spec
  02 Evidence). The module brackets IPv6 addresses in nginx `listen`.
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
  `/dev/shm`, `/dev/mqueue` and `/dev/hugepages`) are read-only inside every
  unit, and core dumps are off (`LimitCORE=0`). Privileged `+`
  `ExecStartPre` commands (`makeRepo`) run with `HOME=/var/empty`.
- `rgs-<network>-http`, `rgs-<network>-postgresql`, and its
  `-backup`/`-backup-check` units mask local resolver socket directories and
  `/run/dbus` with `InaccessiblePaths` through `nix/resolver-mask.nix` (spec
  01).
  - With `backup.type = "s3"`, PostgreSQL and its backup/check units unmask
    resolver sockets for endpoint DNS and keep `-/run/dbus` masked.
  - `rgs-<network>-http` keeps `AF_INET` and `AF_INET6` without
    `IPAddressDeny`. Resolver masking therefore blocks only Unix-socket
    resolvers and D-Bus on it, and direct IP DNS remains reachable on the
    network.
  - `rgs-<network>` is not masked because it resolves peers.
  - `rgs-<network>-freshness-check` is not masked because it already denies
    `AF_UNIX`.

## Boundaries

The module owns RGS, its PostgreSQL instance and their state. It does not
own:
- bitcoind beyond enabling it with REST when `bitcoind.remote` is unset. Its
  blocks may sit on a slow disk, which slows only RGS's first sync.
- the build a deployment sets as `package`. The module writes the same
  environment for any build and checks nothing of it.
- the gossip peers. They are public nodes that may go away or stop
  answering.
- pruning. RGS keeps every update it has seen.
- who reads bitcoind's REST, which is enabled when `bitcoind.remote` is
  unset. Spec 02 lets every local user and every `rpc.allowFrom` source read
  it without credentials.
- backups beyond spec 01's. The graph comes back from peers, so the module
  needs none and leaves `backup.enable` off. A host turns it on to restart
  from a backup rather than resync. The cost is `retention` full copies of a
  database that is never pruned, plus WAL archived every `archiveTimeout`
  while gossip arrives.
- TLS. The snapshots are served in plain HTTP.
- serving snapshots when `http.enable` is `false`. The host or an external
  reverse proxy owns serving `/var/lib/rgs-<network>/symlinks`, reading it
  via group `rgs-<network>`, and mapping `/snapshot/v2/<timestamp>` to
  `symlinks/v2/<timestamp>.bin`.

The module assumes the peers send the two-week backlog. LDK asks only the
first five connections for it, and an eclair node does not answer.

## Failure modes

- No peer connects. RGS exits and restarts every 30 s. No snapshot is
  written, and old ones stay.
- PostgreSQL stops or restarts. RGS's connection task panics with
  "connection error", RGS aborts, and systemd restarts it every 30 s until
  PostgreSQL is back. RGS then waits for peers and gossip again before its
  next snapshot.
- A crash while RGS rewrites `network_graph.bin` (every 10 min, in place)
  loses that cache. RGS starts from an empty graph and refills it from peers.
  The database is kept.
- Every 3 h, between deleting the old `snapshots` and `symlinks` and
  renaming the new ones, a request gets 404.
- nginx stops. Requests fail until systemd restarts it 30 s later, and RGS
  keeps writing. A `bindAddress` not yet configured at boot fails the same
  way (inferred, untested).
- `package` lacks PR #109. A v2 client that asks for the latest snapshot's
  reference timestamp gets 404 until the next generation links that
  timestamp as a 3-hour step. So for up to 3 h after each generation, the
  client's hourly polls fail and it keeps the graph it has (inferred from
  the link rule above, untested).
- `package` lacks the cached-graph restart fix. A restart of RGS with a
  populated `network_graph.bin` stalls before the snapshotter starts until a
  peer sends a new `channel_announcement`. nginx keeps serving stale
  snapshots with HTTP 200, and `rgs-<network>-freshness-check.service` fails
  once `update_time.txt` ages past `freshnessCheck.maxAge`. This is inferred
  from `src/tracking.rs:123` and `src/downloader.rs:64,101` at
  `5e9bf584934f`, and is untested in VM tests after the move to
  `79588567ef50`.
- The state is lost. RGS resyncs from peers. Clients see the full graph again
  only once RGS writes its first snapshot.
- Remote bitcoind REST is unreachable, or returns HTTP 404/403 because REST
  is off. Channel verification fails, or RGS exits and systemd restarts it
  every 30 s (inferred). Unreachable includes at boot before the network is
  up, since remote units drop local `bitcoind-<network>` ordering without
  adding `network-online.target`.
- RGS stops publishing new snapshots while it remains active.
  `rgs-<network>-freshness-check.service` fails once
  `symlinks/update_time.txt` ages past `freshnessCheck.maxAge`.

## Constraints

- The data is public gossip, signed by its nodes. RGS strips the signatures,
  so a client trusts the server's verification. Over plain HTTP the client
  also trusts the path, because whoever sits on it can alter the graph. So
  `firewall.interfaces` must name links whose path is trusted.
- The database grows without bound (Evidence). On mainnet it needs room on a
  disk and an operator watching it.
- Unfiltered, each generation logs three lines per 3-hour step since 2022,
  one for the step and one per link. That was about 43,100 lines at `info` on
  2026-12-02 (14,371 steps), and 24 more each day. It is past journald's
  default limit (10,000 per 30 s before disk-space scaling), beyond which
  journald drops RGS's lines, warnings included. The filter matches
  upstream's wording. If upstream rewords those lines, they come back and
  `tests/rgs.nix` fails.
- Every generation deletes and recreates its links, 2 × ((t −
  1,640,995,200) / 10,800 + 1) of them for reference timestamp t. That was
  28,744 at 2026-12-02 09:00 UTC, and 16 more each day. Every target except
  the two dummies' is too long for ext4 to keep in the inode, so on ext4 with
  4 KiB blocks each link takes a block. That was 112 MiB per network then
  (`du` 114M with the directories), and about 23 MiB more a year. Inferred:
  that much is freed and allocated again each generation.
- The default HTTP ports 38011 (mutinynet) and 58011 (signet) fall inside
  Linux's default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). Hosts either reserve them in
  `net.ipv4.ip_local_reserved_ports` or override `port`.

## Evidence

Read 2026-11-29 unless stated. RGS at 5e9bf584934f (PR #109 on 3980d6e9),
ldk-node at 179b4b26.
- ldk-node builds the P2P gossip verifier from
  `chain_source.as_utxo_source()` (src/gossip.rs:40-44), which is `Some`
  only for bitcoind (src/chain/mod.rs:288-295).
- ldk-node's RGS client requests `{server_url}/{timestamp}`, with `0` on a
  fresh graph, hourly, with a 5 s timeout and a 15 MiB cap:
  src/gossip.rs:79-84, src/builder.rs:2306-2307, src/config.rs:125,144,147.
- rust-lightning's RGS client reads versions 1 and 2, reads node details only
  from 2, and rejects a chain hash unlike its graph's:
  lightning-rapid-gossip-sync/src/processing.rs:74-89, rust-lightning
  d7a98064.
- The network is `bitcoin`, `mainnet`, `testnet`, `signet`, or `regtest`.
  Anything else panics with "Invalid network": src/config.rs:55-64. The
  package's check pins that, and exit status 134 (`panic = "abort"`,
  Cargo.toml:26).
- Upstream lacks PR #109, read 2026-12-13. The PR is open and unmerged
  (`gh api repos/lightningdevkit/rapid-gossip-sync-server/pulls/109`), and
  upstream's main is still its base, 3980d6e (2026-09-15). There the
  reference timestamp's dummy is linked in the v1 directory alone
  (src/snapshot.rs:147-150), and each generation links every earlier 3-hour
  step, reference − i × interval for i ≥ 1, in both (:160-199). The
  package's commit names the fork's patch and why
  (`git log --grep 'v2-reference-symlink'`).
- The graph and every snapshot use `ChainHash::using_genesis_block` of that
  network: src/lib.rs:90,226, src/serialization.rs:132. BIP 325: "The genesis
  block is the same for all signet networks" (Genesis Block and Message
  Start).
- `RAPID_GOSSIP_SYNC_SERVER_CACHES_PATH` is lowercased: src/config.rs:85.
- The database host, user and name come from the environment, and a password
  only if set: src/config.rs:89-106. tokio-postgres 0.7.5 takes a host that
  starts with `/` as a socket directory: src/config.rs:274-284. The
  connection is plain: src/lib.rs:188.
- REST requests are `blockhashbyheight/<height>.bin`, then the block:
  src/verifier.rs:86,103, at `BITCOIN_REST_DOMAIN`, `_PORT`, `_PATH`:
  src/config.rs:109-117.
- The default `LN_PEERS` is a single node: src/config.rs:375. RGS waits for
  five connections (src/config.rs:43, src/tracking.rs:85-93) and panics with
  none: src/tracking.rs:96.
- LDK 0.1.7 asks only its first five connections for a gossip backlog:
  lightning/src/routing/gossip.rs:366-368. eclair answers
  `gossip_timestamp_filter` without a backlog: eclair#2243.
- Caught up means fewer than 20 new messages in 5 s, with announcements and
  updates received: src/tracking.rs:123,147. Snapshots start only after that:
  src/lib.rs:163.
- The snapshot interval is multiples of 10,800 s: src/config.rs:25,46-52. A
  generation's reference timestamp is rounded down to a multiple of the
  interval, and the next generation waits for the next multiple plus 5 s:
  src/snapshot.rs:46,55-60,75. There is one link per 3-hour step since
  2022-01-01 per version, with a line logged for each step and each link:
  src/snapshot.rs:160,166,194,208. The reference timestamp is linked for v1
  and v2: src/snapshot.rs:151 (PR #109). RGS deletes, then renames:
  src/snapshot.rs:218-224.
- The graph cache is written every 10 min, truncated in place:
  src/lib.rs:149,176.
- There is no DELETE outside the tests: `grep -rn DELETE src`. One mainnet
  operator reported 67,409,921 `channel_updates` rows: RGS issue #104,
  2025-11-12. Inferred from the schema: about 20-25 GB at that count.
- CLN on regtest fakes fee estimates unless told not to:
  plugins/bcli.c:815-816, CLN v26.04.1, which `tests/rgs.nix` uses.
- `tests/rgs.nix`, 2026-11-30: two CLN nodes open a public channel on
  regtest. RGS, peered with one, verifies it over REST, stores it, and
  serializes one full delta of 1 announcement and 2 updates as v1 and v2
  (the log counts v1's: src/snapshot.rs:123-130). The v2 snapshot carries
  regtest's chain hash (`06226e46…88910f`, internal byte order), its
  reference timestamp is linked in v1 and v2, and group `rgs-regtest` reads
  it through its link. The generation logged 14,349 steps and 28,698 links.
  Restarting PostgreSQL makes RGS panic at src/lib.rs:192 ("connection error:
  db error: FATAL: terminating connection due to administrator command") and
  systemd start it again.
- journald drops a service's messages past 10,000 in 30 s by default, scaled
  by free disk space, and logs how many: journald.conf(5),
  RateLimitIntervalSec=. `LogFilterPatterns=` discards a unit's messages
  matching a `~` pattern: systemd.exec(5), systemd 253 and later. Read
  2026-12-02 on systemd 260. On the maintainer's desktop the same day,
  mutinynet's first generation, unfiltered, logged "Suppressed 20954 messages
  from rgs-mutinynet.service". 22,744 messages were kept, and "Sleeping until
  next snapshot capture" was among those lost.
- RGS prints each line as `<level> [<module> : <file>, <line>] <message>`:
  src/types.rs:38. The filter matches the `] ` ending that prefix, then the
  message.
- `tests/rgs.nix`, 2026-12-02, with rgs-regtest's log rate limit at 1,000 per
  30 s (before journald's disk-space scaling): the filtered unit's journal
  holds fewer than 2,000 lines after its first generation, and "Sleeping
  until next snapshot capture", logged right after the last link, arrives.
  Without the filter, the same test fails on the count: the unit's journal
  held 11,570 lines. Had the filtered lines counted toward the limit, that
  line would have been dropped as on the desktop.
- A link's target is `../snapshots/` (v2: `../../snapshots/v2/`) and
  `snapshot__calculated-at:<timestamp>__range:<scope>-scope__previous-sync:<timestamp>.lngossip`,
  101 bytes at its shortest (v1, scope 10,800). The reference timestamp's
  dummy is `empty_delta.lngossip`: src/snapshot.rs:70,95,127,139,153,198.
  ext4 stores a symlink's target in the inode "if the target string is less
  than 60 bytes long", otherwise in data blocks:
  Documentation/filesystems/ext4/ifork.rst, linux 693c2e04e3f1, read
  2026-12-02. On the maintainer's desktop (ext4) that day,
  `symlinks/v2/0.bin`'s target was 113 bytes in 8 512-byte blocks, with the
  link created at 12:00:05 UTC for reference timestamp 12:00.
- The maintainer's desktop, mutinynet, 2026-12-02. With one peer connected,
  RGS caught up 15 s after start, and `0.bin` was 16,373 bytes. Restarted
  with the seven default peers, it logged "Connected to 5 Lightning peers".
  Each of the seven connected, and 03fd9a37 dropped seven times and
  reconnected. RGS caught up 35 s after start. The database was at 1,494
  announcements and 1,267 updates (10,070 kB, its data directory 66M).
  `0.bin` was 21,636 bytes, MemoryPeak was 207 MB for RGS and 156 MB for
  PostgreSQL, `network_graph.bin` was 1.1M, `snapshots` 376K, and `symlinks`
  114M. mutinynet.com counted 946 open channels that day
  (`/api/v1/lightning/statistics/latest`). What accounts for the database's
  548 more announcements is not known.
- The maintainer's desktop, mutinynet, 2026-12-05, unarchived (WAL position,
  `pg_stat_wal`): the database 38 MB, its data directory 94M. 426 MB of WAL
  in 2 days 19 h since initdb (152 MB a day, the first sync included), 0.98
  MB in a 15-minute window (94 MB a day). 67,442 full-page images among
  534,058 records. Inferred with spec 01's Evidence (a switched segment's
  zeroed remainder is 541 bytes under zstd): archived, that is the WAL after
  zst plus under 1 MB a day of switches.
- RGS has no HTTP listener. Nothing in Cargo.toml's `[dependencies]` serves
  HTTP, and src binds no socket. Its README serves `symlinks` with
  `python3 -m http.server 8011` as a demo: README.md:8-28.
- `tests/rgs.nix`, 2026-11-30: `/snapshot/v2/0` returns the bytes of
  `symlinks/v2/0.bin`, and the reference timestamp returns 200.
  `/snapshot/v2/1`, `/snapshot/v2/0.bin`, `/snapshot/0` and `/` return 404.
  nginx listens on 127.0.0.1 alone and logs each request to the unit's
  journal. In `tests/rgs-lan.nix`, a LAN machine on the named interface
  fetches a snapshot. One on the other interface reaches the host but not the
  port.
- Peers, mainnet, 2026-12-02. The source is 1ml.com's
  `/node?order=channelcount&json=true`: its top 50 with each node's announced
  `addresses` and `last_update`, the newest 2026-12-02 11:51 UTC.
  - 2026-11-29's five came from mempool.space's connectivity ranking, whose
    lightning data stops at 2026-06-16
    (`/api/v1/lightning/statistics/latest`, and each node's `updated_at`).
    The ranking now returns `[]`.
  - A TCP connect (bash `/dev/tcp`, 6 s timeout) to the sockets mempool.space
    gives LNT.Thailand and Sunny Sarah timed out. 1ml.com lists Sunny Sarah
    at another socket and LNT.Thailand outside its top 50.
  - The default is the first seven, by channel count, of the top 30's nodes
    with an IPv4 socket that accepted that connect and a node announcement
    from the last 30 days, one per host and per operator (an alias family,
    such as LNBiG's Hub-1 to Hub-3), without ACINQ, an eclair node: Kraken
    (498), block-iad-1 (443), LNBiG [Hub-1] (412), CoinGate (379), okx (280),
    02a98e8c (alias ed528ad49bedd1f7a638a, 265) and Strike (246).
  - BCash_Is_Trash (279) last announced on 2026-07-19. kappa, in
    2026-11-29's five, ranks 13th.
  - There are seven for the reason given for mutinynet's.
- Peers, mutinynet, 2026-12-02. The sources are mutinynet.com's
  `/api/v1/lightning/nodes/rankings/connectivity` and
  `/api/v1/lightning/nodes/<id>`.
  - Of 2026-11-29's four, chosen from the top ten's clearnet nodes with
    channels, only Faucet LND accepted a connection. On the maintainer's
    desktop, RGS failed 32 times on each of Olympus by ZEUS, mutiny-zaprite-2
    and litd-trader-rajat, and a TCP connect to each (bash `/dev/tcp`, 6 s
    timeout) was refused.
  - The default is the top 30's clearnet nodes that accepted that connect, by
    channel count, one per host: Faucet LND (463), an unnamed node whose
    alias is its id's prefix, 035a4e76 (24), yellowcard-collection-test (23),
    cumulo-mutinynet (19), arc-remote-signing-node (11), Megalith LSP
    MutinyNet (10), playground-bridge-mutinynet (9).
    fulfillment-prod-mutinynet-1 (10) shares arc-remote-signing-node's host.
  - There are seven rather than five because RGS warns when it is given five
    or fewer (src/tracking.rs:72) and waits at startup for five connections
    or every attempt's end. A spare keeps one dead peer from holding it up.
  - A TCP accept is not a Lightning handshake or a gossip backlog. The host's
    RGS log shows those.
- Read 2026-12-25: `src/snapshot.rs:213-224` (at `5e9bf584934f`) writes
  `symlinks_pending/update_time.txt` with Unix epoch seconds right before it
  removes `snapshots/` and `symlinks/` and renames the pending directories
  into place.
- Read 2026-12-25 on systemd 262:
  - `systemd.exec(5)` documents `RuntimeDirectoryPreserve=restart` as
    preserving `RuntimeDirectory=` across both automatic (`Restart=`) and
    manual (`systemctl restart`) restarts while removing it on stop, and
    `RestrictAddressFamilies=none` as denying all socket address families.
  - `systemd.unit(5)` documents `Requisite=` as failing immediately, without
    starting the listed unit, when that unit is not already active.
  - `systemd.timer(5)` documents `OnCalendar=` as defining wallclock calendar
    timers, whereas `OnUnitActiveSec=` schedules relative to when the unit
    being activated was last activated. From that, `OnCalendar=hourly`
    continues firing after a `Requisite=` miss (inferred, and timer-triggered
    skipped-tick rescheduling is untested).
- `tests/rgs.nix`, 2026-12-25, covers
  `rgs-regtest-freshness-check.service`:
  - It succeeds against the fresh snapshot, fails on a timestamp 14,401 s old
    logging `snapshot stale` and `maxAge=14400s`, and succeeds again once
    `update_time.txt` is restored.
  - A malformed `update_time.txt` (`not-a-number`) fails in under 3 s without
    retrying, logging `malformed timestamp`.
  - With `update_time.txt` present and `symlinks/v2/0.bin` moved aside, the
    check exhausts the retry loop (at least 11.5 s) and fails logging
    `snapshot missing or unreadable`.
  - With `update_time.txt` moved aside while `rgs-regtest` runs, the check
    succeeds within initial-sync grace (logging `within initial-sync grace`,
    exercising `sleep 3` and `stat -c %Y /run/rgs-regtest` inside the
    sandbox). It fails once `/run/rgs-regtest`'s mtime is aged to 14,401 s
    ago (logging `no snapshot after` and `maxAge 14400s`), and succeeds again
    once both are restored.
  - `rgs-regtest-freshness-check.timer` carries `OnCalendar=hourly` with a
    scheduled `NextElapseUSecRealtime`.
  - Across the PostgreSQL restart that crashes and restarts
    `rgs-regtest.service`, `/run/rgs-regtest` keeps the same mtime.
  - A clean `systemctl stop` removes `/run/rgs-regtest`. After it, starting
    `rgs-regtest-freshness-check.service` fails with result `dependency`
    without starting `rgs-regtest.service`, and the timer keeps a scheduled
    `NextElapseUSecRealtime`. Starting `rgs-regtest.service` recreates
    `/run/rgs-regtest` as mode `750` owned by `rgs-regtest`.
  - `systemd-analyze security --offline=true` scores
    `rgs-regtest-freshness-check.service` at 0.2 (`SAFE`), and `tests/rgs.nix`
    checks `--threshold=2`.
- Read 2026-12-25: at `5e9bf584934f` (upstream `3980d6e` catch-up logic),
  `src/downloader.rs:64,101` increments `router.counter` only on newly
  received wire messages, and `src/tracking.rs:123` requires
  `previous_announcement_count > 0 && previous_update_count > 0 && counter.channel_updates > 1`.
- Read 2026-12-25: RGS at `79588567ef50` (fork branch `lsp`: PR #109
  `5e9bf58` plus cached-graph catch-up `cedf7f9`).
  - `src/lib.rs:81-87,124-151,156-183,187-201` reads cached
    `network_graph.bin` on start, calls
    `remove_stale_channels_and_tracking()` before backfilling and counting
    `CachedGossipCounts`, runs the initial `persist_network_graph` via
    `spawn_blocking(...).await` after `Initial sync complete!` and before
    starting `Snapshotter`, and schedules the 10-minute periodic cache loop
    with `interval_at(now + 10 min, 10 min)`.
  - `src/tracking.rs:25-44,145-152,175-177,191-194,233-301` combines wire
    counts with `CachedGossipCounts` via `saturating_add` in `is_caught_up`
    (requiring `iteration > 1`, `new_message_count < 20`,
    `announcements > 0`, `previous_updates > 0`, and `current_updates > 1`).
  - Its 6 unit tests run at build time (`doCheck = true`,
    `cargoTestFlags = [ "--lib" ]`, `checkFlags = [ "tracking::" ]`,
    `6 passed; 0 failed`), while PG-dependent tests in `src/tests/mod.rs` stay
    excluded.
- `tests/rgs.nix`, 2026-12-25 (at `79588567ef50`): after the first snapshot
  completes, `/var/lib/rgs-regtest/network_graph.bin` is non-empty. A manual
  `systemctl restart rgs-regtest` with no new channels announced:
  - preserves `/run/rgs-regtest`'s mtime
  - spawns a new PID that logs `Initialized from cached network graph!`,
    `Backfilling latest gossip from cached network graph`,
    `caught up with gossip!`, `Initial sync complete!`, and
    `Sleeping until next snapshot capture`
  - strictly advances `update_time.txt` (`t2 > t1`)
  - keeps `symlinks/v2/0.bin` valid and served over HTTP
  - passes `rgs-regtest-freshness-check.service`
- `tests/rgs.nix`, 2026-12-25, verifies:
  - `LimitCORE == 0` on `rgs-regtest`, `rgs-regtest-postgresql`,
    `rgs-regtest-http` and `rgs-regtest-freshness-check`
  - read-only `/run`, `/dev/shm`, `/dev/mqueue` and `/dev/hugepages` (when
    present) on the first three
  - mode `0` and empty listings for `/run/nscd`, `/run/systemd/resolve` and
    `/run/dbus` inside `rgs-regtest-postgresql` and `rgs-regtest-http`
  - nginx `/dev/log` syslog logging for `GET /snapshot/v2/0`

  Hardening patterns are adapted from `bitcoinix/bitcoinix` `85ad9aa4`
  (`pkgs/lib.nix:27-32,72-86,235-238`, `modules/security.nix:39-59`, MIT).
- `tests/rgs-assertions.nix` (2026-12-25) pins `listen [::1]:38011;`.
  `tests/ipv6-listeners.nix` (2026-12-25) verifies `rgs-regtest-http` on
  `[::1]:18011`, and on `bindAddress = "::"` observes an IPv6-only socket
  (`[::]:18011`, accepting `[::1]` and refusing `127.0.0.1`).
- Checked 2026-12-25: `rapid-gossip-sync-server` `7958856`
  `src/config.rs:55-64` matches only `"mainnet"`, `"bitcoin"`, `"testnet"`,
  `"signet"` and `"regtest"`, and panics with `"Invalid network"` on
  `"testnet4"`. `tests/rgs-assertions.nix` pins that `signet` requires
  `peers` and that `testnet4` is absent. `checks/flake-assertions.nix`
  verifies `rgs-signet` environment and nginx listener alongside every other
  module with zero TCP port collisions.
- Checked 2026-12-25: `rapid-gossip-sync-server` `7958856`
  `src/verifier.rs:85-103` fetches historical funding blocks by height over
  REST (`blockhashbyheight/<height>.bin`, then full block).
  `tests/rgs-assertions.nix` pins that setting
  `services.lsp.bitcoind.<network>.prune` fails evaluation.
- Verified 2026-12-25: `tests/rgs-assertions.nix` pins that `http.enable`
  defaults to `true`, that `http.enable = false` omits
  `rgs-<network>-http.service` and listener assertions while keeping
  `rgs-<network>` and `rgs-<network>-freshness-check`, and that
  `firewall.interfaces` with `http.enable = false` fails evaluation.
- Verified 2026-12-25: `tests/rgs.nix` (`noHttp` specialisation) verifies
  that switching to `http.enable = false` leaves `rgs-regtest-http.service`
  `not-found` and port `18011` closed, while `rgs-regtest` restarts and
  writes a fresh snapshot under `0750` `rgs-regtest:rgs-regtest`. Group
  `rgs-regtest` reads `symlinks/v2/0.bin`, `nogroup` fails with `Permission
  denied`, and `rgs-regtest-freshness-check.service` succeeds.
- Verified 2026-12-25: `lightning-block-sync 0.1.0`
  (`src/http.rs:87-93,134-140`, `src/rest.rs:35`) formats
  `Host: {host}:{port}` without IPv6 brackets while `ToSocketAddrs` rejects
  brackets, so `bitcoind.remote.address` rejects IPv6.
  `tests/rgs-assertions.nix` pins IPv4 decoupling, local `prune` bypass,
  omitted `user`, IPv6 and wildcard rejection, and option type checks.
  `tests/remote-bitcoind.nix` verifies RGS syncing and verifying a channel
  over IPv4 remote REST with no local bitcoind.
- `tests/rgs-assertions.nix` (2026-12-25) pins that `rgs` evaluates
  `postgresql.cluster` backup assertions (`s3` without encryption and `posix`
  without `directory` fail) and drops `PrivateNetwork`, `IPAddressDeny`, and
  `InaccessiblePaths` on `type = "s3"` while keeping `-c listen_addresses=`.
- `checks/flake-assertions.nix` (2026-12-25) pins that a POSIX
  `rgs.regtest.backup.directory` overlapping `bitcoind`'s `blocksDir` or
  `ldk-server`'s state directory fails evaluation.
- Checked 2026-12-26: `psql-rgs-<network>` and `pgbackrest-*` come from the
  same code as VSS's (`nix/postgresql.nix`), whose runtime behaviour spec
  01's VM test covers. `tests/rgs-assertions.nix` pins
  `--dbname=rgs-mutinynet`, and no VM test runs the RGS wrappers.

## Open questions

- Mainnet's memory, database size and growth, and the time to the first
  snapshot are unmeasured. Mutinynet's on its first day are in Evidence, and
  its growth is not.
- Whether the default peers send a full graph, or RGS needs others.
- Pruning, once the growth rate is known.
- Mutinynet's archived WAL a day, read from its repository rather than
  inferred from one unarchived window.
