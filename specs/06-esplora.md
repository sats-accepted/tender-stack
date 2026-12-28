# Spec 06: Esplora

## Motivation

Upstream ldk-node dropped Electrum (Evidence). An ldk-node client that
moves off Electrum reads the chain through an Esplora REST server.
`nixosModules.esplora` runs Blockstream's electrs over this
repository's bitcoind (spec 02), with one instance per network under
`services.lsp.esplora.<network>`, for clients on the LAN or the host.
It serves mainnet, mutinynet, testnet4, signet, and regtest for a
client's own VM tests. Fulcrum (spec 03) still serves Electrum clients
alongside it.

Such a client calls three groups of paths on one base URL:
- Its wallet sync pages through a script's history.
- Its channel sync asks by txid and outpoint.
- It broadcasts single transactions and, for zero-fee commitments,
  packages. It probes for package support at startup.

Rejected:
- mempool's fork of electrs. The first page of a script's history holds
  50 entries, mempool entries first, and the client pages through the
  chain from the last txid on that page. With 50 or more unconfirmed
  transactions to one script, that txid is unconfirmed, and the fork
  skips the script's confirmed history (read, not run). A third party
  can cause this by paying to a watched script.
- nixpkgs 26.05's `blockstream-electrs`. It links nixpkgs' RocksDB
  10.10.1, but the crate was built for 10.4.2. See the package's
  commit message, `git log --grep "RocksDB 10.4.2"`.
- An RPC user for local bitcoind. The only alternative electrs offers to
  a cookie file is `--cookie USER:PASS`, which puts a secret on its
  command line. For remote bitcoind (`bitcoind.remote`), the module
  instead takes the password from `LoadCredential=` and writes
  `USER:PASS` to a `0600` runtime cookie file. This keeps secrets off
  the command line.
- Importing blocks from bitcoind's blk*.dat files. electrs reads them
  with default signet's network magic only, and mutinynet's magic
  differs. The module therefore imports over JSON-RPC on every network,
  which also keeps bitcoind's blocks directory closed to electrs.

## Behaviour

- `services.lsp.esplora.<network>.enable` runs `esplora-<network>` from
  `package`. When `bitcoind.remote` is unset (the default), it also turns
  on `services.lsp.bitcoind.<network>` and fails evaluation if
  `services.lsp.bitcoind.<network>.prune` is set. It needs no txindex.
  `package` defaults to `packages.blockstream-electrs`. It always comes
  from this flake's `electrs` input, whatever
  `services.lsp.useVersionLockedPkgs` says, so its crate and linked
  RocksDB stay matched. The unit runs the package's `bin/electrs`.
- electrs serves the Esplora REST API over plain HTTP on
  `bindAddress:port`. The address is loopback by default. The default
  port is 3000 for mainnet, 3003 for mutinynet, 3004 for testnet4, 3005
  for signet, and 3002 for regtest. electrs answers every path an
  ldk-node client calls: tip height and hash, recent blocks, block by
  height, header and status, a transaction, its raw bytes, status,
  merkle-block proof and output spends, a script's history and its
  pages, fee estimates, and `POST /tx` and `POST /txs/package`.
- `POST /txs/package` returns 200 with bitcoind's result, whether or
  not bitcoind accepted the package. It returns 400 when bitcoind
  refuses the call itself.
- A script's history comes in pages. The first page holds up to 50
  mempool entries and then up to 25 confirmed ones. Each later page
  holds up to 25 confirmed entries older than the txid the request
  names.
- electrs' Electrum and Prometheus listeners cannot be turned off.
  The Electrum listener always binds an ephemeral port on 127.0.0.1.
  The Prometheus listener binds `127.0.0.1:0` when `monitoringPort` is
  `null` (default), or `127.0.0.1:<monitoringPort>` (`1024-65535`) when
  set. `monitoringPort` stays on loopback, and the module never opens it
  in the firewall. Evaluation fails if it collides with the `port` or
  `monitoringPort` of any enabled network.
- Five optional RocksDB and initial-sync options default to `null` or
  `false`. When unset, electrs' upstream defaults apply:
  - `dbBlockCacheMb` sets the shared LRU block cache across all three
    databases (upstream 24 MiB).
  - `dbWriteBufferSizeMb` is set per database (upstream 256 MiB).
  - `dbParallelism` ranges from 1 to `2147483647` (upstream 2).
  - `cacheIndexFilterBlocks` is a boolean flag (upstream off). It places
    SST index and filter blocks in the shared block cache, pinning L0,
    instead of keeping them unbounded on the heap.
  - `initialSyncBatchSize` defaults upstream to 250 blocks.
- By default (`bitcoind.remote = null`), electrs imports blocks from the
  local bitcoind over JSON-RPC on 127.0.0.1. It authenticates with the
  cookie at bitcoind's `rpc.cookieFile`, as a member of `rpc.group`,
  through a link that the unit makes in its runtime directory at each
  start. electrs reads the cookie at each connection, so a restarted
  bitcoind, which has a new cookie, serves it again.
- With `bitcoind.remote` set (`address`, `port`, `user`,
  `passwordFile`), the module:
  - does not enable the local `services.lsp.bitcoind.<network>`,
  - drops the `bitcoind-<network>` unit ordering and the `rpc.group`
    membership,
  - skips the local `prune` assertion,
  - passes `--daemon-rpc-addr`, bracketed for IPv6 (`[addr]:port`),
  - loads `passwordFile` (outside the Nix store) through systemd
    `LoadCredential=`,
  - writes `<user>:<password>` (no trailing newline, mode `0600`) to
    `$RUNTIME_DIRECTORY/<subdir>/.cookie` in an unprivileged
    `ExecStartPre` that refuses to start if the credential is empty.

  `user` allows letters, digits, `_`, and `-`, and excludes
  `__cookie__`. `address` rejects wildcards (`0.0.0.0`, `::`). The
  remote bitcoind must run unpruned and whitelist the 12 RPC calls in
  Evidence. HTTP Basic Auth is cleartext, so use it only over a trusted
  private link.
- electrs replaces each of its RPC connections to bitcoind once the
  connection is 20 s old, just before that connection's next request.
  The new connection costs one connect and one handshake on loopback.
  bitcoind still closes a connection left idle past its timeout, but
  electrs replaces it before reusing it. A client's request therefore
  never waits on a connection that bitcoind has closed.
- `lightMode` (default true) runs electrs' light mode. electrs leaves
  raw transactions and block metadata out of its index and asks bitcoind
  for them on each request. Each mode's index lives in its own
  directory, `/var/lib/esplora-<network>/light` or `.../full`. Below it,
  electrs keeps a directory named for its network (`signet` for
  mutinynet and signet, `testnet4` for testnet4). Switching modes starts
  a new index beside the old one, which is a full reindex from genesis.
  electrs serves once the new index is caught up. The old directory
  stays until you delete it by hand.
- The index lives in `/var/lib/esplora-<network>`. The unit uses a
  dynamic user, so systemd keeps the directory in
  `/var/lib/private/esplora-<network>`. The unit requires the mount that
  holds that directory, so a host can put the index on another disk by
  mounting it there. A mount at `/var/lib/esplora-<network>` or below it
  fails evaluation. So does a mount below
  `/var/lib/private/esplora-<network>`, such as on a mode's directory.
  The unit would not wait for it, and a mode switch would build the new
  index beside it, on the disk beneath.
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`. `bindAddress` accepts IPv4 or non-link-local
  IPv6 addresses. It excludes IPv4-mapped IPv6 `::ffff:0:0/96` and
  unscoped link-local `fe80::/10` (spec 02 Evidence). Naming an
  interface while `bindAddress` is on loopback fails evaluation. While
  `firewall.managed` is on (default `true`), a `bindAddress` beyond
  loopback while `networking.firewall.enable` is off fails evaluation.
  Setting `firewall.managed = false` opts out for external firewalls
  and forbids `firewall.interfaces`, as in spec 01.
- `/run` (outside the unit's own `RuntimeDirectory`) and `/dev`
  (including `/dev/shm`, `/dev/mqueue` and `/dev/hugepages`) are
  read-only inside the unit, and core dumps are off (`LimitCORE=0`).
  Local resolver socket directories are not masked because the unit
  already denies `AF_UNIX`.
- The unit's exposure under `systemd-analyze security` stays at or below
  1.1.

## Boundaries

The module owns the electrs unit, its command line, and the firewall
rule for its port. It does not own:
- bitcoind, which spec 02 owns. When `bitcoind.remote` is unset, the
  module only turns it on.
- Admission. The API has no authentication, so the named interfaces
  are the only access control, and the host decides what reaches them.
- TLS.
- Backups. The index is derived from bitcoind's chain.
- The disks. A host that mounts another disk at the index directory
  owns that mount, as in spec 03.
- Deleting an index left behind by a mode switch.

## Failure modes

- On a first start, or while bitcoind is in initial block download,
  electrs waits until bitcoind has left IBD. It then indexes every block
  up to bitcoind's tip over JSON-RPC, and only then opens its HTTP port,
  catching up in the background on blocks found meanwhile. Until then,
  clients cannot connect.
- When bitcoind stops or restarts, electrs reconnects with the new
  cookie and follows the chain again.
- If electrs reuses a connection after bitcoind closed it, that request
  costs 3 s, because electrs waits that long before it reconnects and
  retries. The 20 s replacement leaves two ways for this to happen. If
  the new connection cannot be opened, electrs keeps the old one and
  tries again only after 30 s. If the new connection fails its
  handshake, the request takes the same 3 s path.
- If electrs exits with an error, `Restart=on-failure` starts it again
  after 30 s.
- If `port` is taken on `bindAddress`, electrs fails only when it opens
  its HTTP listener, after its first indexing pass. On a first start,
  that can be hours or days after the unit started. It then restarts
  every 30 s, each time over the index it has, until the port is free.
  `monitoringPort` binds at startup, before electrs opens the database
  or indexes. A taken `monitoringPort` therefore panics immediately, and
  `Restart=on-failure` retries every 30 s (inferred).
- If the index is lost, or `lightMode` changes, electrs indexes the
  chain again from bitcoind. This takes as long as the first start.
- If the host runs out of memory during electrs' first pass, the
  kernel's OOM killer picks a process (electrs in the Evidence), and
  systemd schedules electrs' restart. After a kill during the full
  compaction, a new start kept the blocks already in the index,
  downloaded every header again, and redid the compaction. After a kill
  during the block import, it would resume from the blocks already
  written (inferred). Whether the new start then fits depends on the
  host's sizing.
- Remote bitcoind can be unreachable, or return HTTP 401 or 403 on wrong
  credentials or missing whitelist calls. Unreachable includes boot
  before the network is up, since remote units drop the local
  `bitcoind-<network>` ordering without adding `network-online.target`.
  In these cases electrs fails and `Restart=on-failure` retries every
  30 s (inferred).
- If the mount that holds the index fails, the unit does not start, as
  in spec 03.

## Constraints

- The API is plain HTTP. Anyone who reaches the port sees which scripts
  and transactions a wallet asks about, and can broadcast through it.
  Anyone on the path can withhold or rewrite replies. The named
  interfaces must therefore reach only clients the host trusts.
- Where bitcoind has no fee estimate, `/fee-estimates` omits that
  target, and ldk-node falls back to 1 sat/vB. On mainnet, ldk-node
  refuses a response with no estimate at all.
- A 400 from `POST /txs/package` carries "RPC error", not bitcoind's
  message.
- Light mode costs one bitcoind call per transaction a client fetches.
- The 20 s replacement assumes that bitcoind closes an idle RPC
  connection after Core's default `-rpcservertimeout` of 30 s. Spec 02's
  module does not expose that flag, and a host that sets it directly
  through nixpkgs' `services.bitcoind` is outside spec 02. A bitcoind
  set to close idle connections below 20 s brings back the 3 s waits.
  electrs' own help text advises minutes for this flag, to avoid a
  reconnect on the request path. Here that reconnect is to loopback,
  with no 3 s wait.
- The first pass needs the most memory. On mutinynet in light mode,
  with electrs' default RocksDB settings, it reached 3.37 GiB, and the
  kernel killed it there during the full compaction. Once caught up,
  electrs held 2.3 GiB, and 1.7 GiB after a restart (Evidence). A
  reindex, after a lost index or a `lightMode` switch, starts a new
  database and so runs the same first pass (inferred from the sentinel,
  Evidence). A restart over a finished index does not (Evidence).

## Evidence

Read 2026-12-15, with electrs at Blockstream/electrs a5e1bd6ed265.
- Upstream ldk-node removed its Electrum chain source in a030ec3 "Drop
  support for Electrum chain syncing" (#1278, 2026-12-08), on its main
  branch at 09dc294.
- mempool's fork at mempool/electrs e55bd2a4a9b5: the first page of
  `/scripthash/:hash/txs` takes up to 50 entries in total, mempool
  entries first, then confirmed ones to fill it (src/rest.rs:978-1022,
  `--rest-default-max-mempool-txs` 50 in src/config.rs:254-256). Paging
  through the chain from a txid that is not confirmed skips the whole
  confirmed history (src/new_index/schema.rs:832-838, inferred from
  reading).
- Paths the client calls: ldk-node 09dc294 src/chain/esplora.rs:100,
  368, 491, 523 (package probe, fee estimates, package and single
  broadcast). bdk_esplora 0.22.3 src/async_ext.rs:189, 222, 338, 452,
  516 (`/blocks`, block by height, script history pages, `/tx/:txid`,
  outspend), paging until a page holds fewer than 25 entries
  (:338-344). lightning-transaction-sync at rust-lightning d7a980641c63
  src/esplora.rs:101, 275-276, 312, 351, 382 (tip hash, header and
  status, outspend, merkle-block proof, raw tx). Paths from
  esplora-client 0.12.3 (603ba6bfb811) and 0.13.0 (0551af337ed4)
  src/async.rs.
- ldk-node maps a 404 from the package probe to
  `ChainSourceNotSupported` and any other error status to
  `ConnectionFailed`: src/chain/esplora.rs:97-117, only when zero-fee
  commitments are required (src/chain/mod.rs:587-603). The probe's two
  transactions spend outputs that no chain has (src/chain/mod.rs:42-54).
- electrs serves those paths: src/rest.rs:1239-1764, with
  `POST /txs/package` at :1686-1747 (since 5e36b935). electrs
  re-serializes a bitcoind result with status 200 (:1742-1746). An RPC
  error becomes 400 "RPC error" (src/daemon.rs:179,
  src/errors.rs:16-19).
- Page sizes: `MAX_MEMPOOL_TXS` 50 and `CHAIN_TXS_PER_PAGE` 25
  (src/rest.rs:54-55, 1418-1435).
- Network magic: rust-bitcoin's default signet (src/chain.rs:49-51).
  Bitcoin Core v32.1 derives a custom signet's magic from its challenge
  (src/kernel/chainparams.cpp:531-533). `--jsonrpc-import` fetches over
  RPC instead (src/bin/electrs.rs:48-61).
- The cookie is at `<daemon-dir>/<network subdir>/.cookie` and is read
  at each connection (src/config.rs:709-724, 894-939). `--cookie` takes
  `USER:PASS` (src/config.rs:203-206).
- Electrum RPC and Prometheus always start (src/bin/electrs.rs:67,
  181-188). Default ports per network: src/config.rs:505-575.
- `--db-dir` gets the network name appended (src/config.rs:478-481).
  `--lightmode` drops the raw-transaction and block-metadata indexes
  (README.md:33-40) and is recorded in the database, which refuses the
  other mode (src/new_index/db.rs:400-417).
- RocksDB keeps up to 100000 files open (src/new_index/db.rs:102).
- electrs refuses a pruned bitcoind and waits out IBD
  (src/daemon.rs:1263-1280). It starts its HTTP listener after its first
  indexing pass returns, and serves a partial index if bitcoind's tip
  moved meanwhile (src/bin/electrs.rs:103-113, 182).
- A target for which bitcoind's `estimatesmartfee` answers with errors
  or -1 is left out of `/fee-estimates` (src/daemon.rs:1829-1849).
  ldk-node falls back to 1 sat/vB where no estimate fits a target, and
  refuses an empty response on mainnet: ldk-node 09dc294
  src/chain/esplora.rs:381-400.
- Re-checked 2026-12-25: RocksDB memory and sync knobs, all left at
  their upstream defaults when the module leaves them unset:
  `--db-write-buffer-size-mb` (256, "RAM usage = size *
  max_write_buffers(2) * 3_databases"), `--db-block-cache-mb` (24,
  shared), `--cache-index-filter-blocks` (boolean flag, off: index and
  filter blocks stay on the heap, about 18 MB per SST file),
  `--db-parallelism` (2, converted to `i32` with `try_into().expect`)
  and `--initial-sync-batch-size` (250)
  (src/config.rs:91-123, 395-422, 824-828; src/new_index/db.rs:111-151;
  src/new_index/schema.rs:73-83, 339;
  src/new_index/schema/reorg.rs:408).
- A database without sentinel 'F' runs a full compaction, then gets the
  sentinel (src/new_index/schema.rs:402-418, src/new_index/db.rs:198-210).
  A new database has none.
- electrs keeps one RPC connection for its main loop and chain queries,
  polled every 5 s (src/bin/electrs.rs:82-126, 198-213), and one per
  thread of a pool of `--daemon-parallelism` threads, 4 by default
  (src/config.rs:279-283, src/daemon.rs:1538-1559). That pool fetches
  new blocks and mempool transactions (src/daemon.rs:1652, 1713) and
  fee estimates for 28 targets (src/daemon.rs:1819-1826,
  src/new_index/query.rs:35). `/fee-estimates` asks bitcoind again once
  its cache is 60 s old (src/new_index/query.rs:27, 303-345), on
  regtest too. Light-mode reads for a client use the main connection
  (src/daemon.rs:1433-1443, 1638, 1739).
- On a connection error, electrs waits 3 s, replaces the connection, and
  retries the request (src/daemon.rs:1415-1419).
- `--daemon-rpc-conn-max-age` (default 0, never) replaces a connection
  at least that old before its next request
  (src/config.rs:285-291, 590-594; src/daemon.rs:600-616, 1354-1363).
  If the new socket cannot be opened, electrs keeps the old one and
  makes no new attempt for 30 s. A handshake error on the new socket
  is returned to the request, which takes the 3 s path
  (src/daemon.rs:50-52, 702-760, 796-820). Connections that serve
  broadcasts and package submissions open per call and never recycle
  (src/daemon.rs:1445-1453).
- Bitcoin Core v32.1 closes an RPC connection idle longer than
  `-rpcservertimeout`, 30 s by default, and keeps one with a request in
  progress. 0 turns the timeout off (src/httpserver.h:42,
  src/httpserver.cpp:1165-1183, 1360). `-rpcmaxconnections` defaults to
  16 (src/httpserver.h:47, src/httpserver.cpp:1361).

- `tests/esplora-regtest.nix` (2026-12-15), regtest, light mode, from a
  second node across the firewall: every path above answers, a script
  with 110 transactions pages in full as bdk_esplora pages it, a
  zero-fee v3 parent with its child is accepted through
  `/txs/package` ("success"), and ldk-node's probe gets 200 with
  `package_msg` "transaction failed". After a restart of bitcoind, which
  rewrites the cookie, the same electrs process (MainPID unchanged,
  NRestarts 0) logged "reconnecting to bitcoind" and served the next
  block. Its HTTP port listens on `bindAddress`, and its
  Electrum and Prometheus listeners on 127.0.0.1 alone, at ports the
  kernel picked. The index is in `light/regtest`, and no `full`
  directory exists. `systemd-analyze security` rates the unit within
  1.1 with `~@resources` filtered, 1.2 without. electrs ran with it.
- The same test, 2026-12-15, with `--daemon-rpc-conn-max-age=20`: 65 s
  after a `/fee-estimates`, the next one asked bitcoind again, answered
  in under 1 s, and electrs logged no reconnect. Without the flag it
  took 3.07 s. With bitcoind stopped for 10 s, electrs logged
  "reconnecting to bitcoind" and served the next block.
- electrs creates the directories below `--db-dir` itself. The unit
  makes only `/var/lib/esplora-<network>`, and the test found
  `light/regtest/newindex` (log "opening DB at
  .../light/regtest/newindex/txstore").
- electrs logs "Electrum RPC server running on 127.0.0.1:0 (refusing
  connections at fd 104857 and above)" under `LimitNOFILE=131072`. It
  sizes its Electrum connection ceiling from that limit
  (src/electrum/server.rs:1046, 1310-1316).

- A mutinynet guest, 2026-12-15 (4 vCPUs, 6 GiB, the index on its own
  volume, light mode, electrs' default RocksDB settings, times in UTC,
  memory from `ps` RSS, `free -m` and the kernel log):
  - First start, 06:17:44: electrs downloaded every header to height
    3675217 by 06:21:11, fetched and indexed every block by 06:32:34
    (RSS 1.67 GiB at 45%, 2.48 GiB at 84%), and compacted txstore in
    60 s. The history database's full compaction began at 06:33:37. At
    06:33:54 RSS was 2.91 GiB and the guest had 404 MiB available. At
    06:36:32 the kernel's OOM killer, invoked by a Fulcrum thread,
    killed electrs, the largest process, at anon-rss 3534260 kB (3.37
    GiB, systemd: "3.4G memory peak"). The kernel's task dump put
    bitcoind at 1.18 GiB and Fulcrum at 0.82 GiB. No other unit
    restarted. systemd scheduled electrs' restart ("activating
    (auto-restart) (Result: oom-kill)"), which was stopped by hand.
  - Second start, 06:38:12, by hand: "3675218 blocks were added", every
    header downloaded again (06:38:21 to 06:41:50), the 40 blocks found
    meanwhile processed in 3 s, then the history compaction (121 s) and
    the cache's (0.3 s), both sentinels set, and the HTTP port open at
    06:44:04. RSS peaked at 2.61 GiB with 704 MiB of the guest
    available, then held at 2.30 GiB with about 1000 MiB available.
  - The index took 8.4 GiB once compacted (`du`).
  - Third start, 07:23:45, at the guest's boot after its memory went to
    8 GiB: every database's sentinel present, no header download and no
    compaction, 3675345 blocks already indexed, the HTTP port open at
    07:24:14. Over the next 10 minutes RSS held at 1.70 GiB.
  - From the guest's link address, caught up: tip height and hash,
    `/blocks`, block by height, header and status, a transaction, its
    hex, raw bytes, status, merkle-block proof and outspend, a script's
    history paged past 200 entries, and fee estimates answered 200.
    ldk-node's probe got 200 with `package_msg` "transaction failed".
    A malformed `POST /tx` got 400. No transaction was broadcast.
  - electrs logged "reconnecting to bitcoind: ... disconnected from
    daemon while receiving" 15 times between 06:44:01 and 06:54:41, up
    to 4 in one second. 10 of them came after it had caught up
    (06:45:55 on).
  - Caught up, before the module set a connection age, between 08:43
    and 09:10, with bitcoind's `http` debug category switched on through
    its `logging` RPC, and electrs' sockets to the RPC port sampled
    every 0.5 s: electrs held 5 connections (in 1178 of 1239 samples).
    The main one stayed open throughout. In 08:59:38 to 09:10:21,
    bitcoind logged 17 "HTTP client idle timeout" lines, every one for
    an electrs socket (none for its other RPC clients), and electrs
    logged 17 reconnects. Matched by port, each reconnect used up one
    socket bitcoind had closed: 16 of those closes are idle timeouts in
    its log, and the 17th fell between two logging windows. A closed
    socket stayed in CLOSE-WAIT until its next use, and a new one
    opened 3.1 s after the reconnect. Over 08:59:38 to 09:04:45, with
    no client, electrs reconnected 4 times.
  - A client on the guest's link address, over 08:43 to 08:54 and
    09:04:45 to 09:10:15, with gaps of 2 to 65 s: block, transaction,
    status, merkle-block proof, outspend and script history answered
    within 55 ms in all 588 requests, all 200. Each `/fee-estimates`
    that refreshed electrs' cache took 3.0 s (12 of 12), with 2 or 3
    reconnects logged at the same instant. The others took under 1 ms.
  - With `--daemon-rpc-conn-max-age=20`, after a boot at 10:30, measured
    the same way over 10:30:42 to 10:41:14 (no client until 10:35:47,
    then the same client until 10:41:05): electrs logged no reconnect.
    bitcoind still logged 16 "HTTP client idle timeout" lines, all for
    electrs sockets, and none of those sockets was used again. electrs
    held 3 to 6 connections and opened 75 over the window. All 240
    client requests answered 200 within 8 ms. Each of the 4
    `/fee-estimates` that refreshed the cache opened 3 to 5 new
    connections to bitcoind in the same second and answered within
    8 ms.
- `tests/esplora-regtest.nix`, 2026-12-25: verifies `LimitCORE == 0`
  and `"Read-only file system"` on `/run`, `/dev/shm`, `/dev/mqueue`
  and `/dev/hugepages` (when present) inside `esplora-regtest`'s mount
  namespace via `nsenter`. Hardening pattern adapted from
  `bitcoinix/bitcoinix` `85ad9aa4` (`pkgs/lib.nix:27-32`, MIT).
- `tests/esplora-assertions.nix` (2026-12-25) pins
  `--http-addr=[::1]:3003`. `tests/ipv6-listeners.nix` (2026-12-25)
  verifies `esplora-regtest` serving `/blocks/tip/height` on
  `[::1]:3002`, and on `bindAddress = "::"` observes a dual-stack
  socket (`*:3002`, accepting both `[::1]` and `127.0.0.1`).
- Checked 2026-12-25: `electrs` `a5e1bd6` defines `--network`
  (`src/config.rs:209-213`), lists `"testnet4"` and `"signet"` in
  `Network::names()` and `From<&str>` (`src/chain.rs:98-106,166-190`),
  sets cookie subdirectories `testnet4` and `signet`
  (`src/config.rs:709-724,895-915`), and uses default HTTP ports `3004`
  for testnet4 and `3003` for signet (`src/config.rs:542-552`). The
  module assigns `3005` to signet so it does not collide with
  mutinynet's `3003`. All five Esplora HTTP ports (`3000-3005`) sit
  below Linux's default ephemeral range (`32768-60999`). Spec 02 notes
  bitcoind's RPC ports. `tests/esplora-assertions.nix` pins
  `--network`, HTTP ports, RPC ports, and cookie links for `testnet4`
  and `signet`, and `checks/flake-assertions.nix` verifies zero TCP port
  collisions across all enabled modules.
- Checked 2026-12-25: `electrs` `a5e1bd6` `src/daemon.rs:1263-1265`
  rejects pruned nodes (`"pruned node is not supported"`).
  `tests/esplora-assertions.nix` pins that setting
  `services.lsp.bitcoind.<network>.prune` fails evaluation.
- Verified 2026-12-25: `electrs` `a5e1bd6` starts its Prometheus HTTP
  listener before opening the database (`src/bin/electrs.rs:67-68`,
  `src/metrics.rs:80-104, 143-163`), serving text metrics including
  `process_memory_rss` and `tip_height` on any path.
  `tests/esplora-assertions.nix` pins default `--monitoring-addr`,
  custom `monitoringPort` with all five tuning flags, negative type
  checks, and same-network and cross-network `monitoringPort` collision
  assertions.
  `tests/esplora-regtest.nix` (`tuned` specialisation) verifies
  `127.0.0.1:4224` serves `process_memory_rss` and `tip_height 111`,
  stays unreachable from `lan`, and serves `/blocks/tip/height` with
  all five tuning flags on `electrs`' command line.
- Verified 2026-12-25: `electrs` `a5e1bd6` `str_to_socketaddr`
  (`src/config.rs:137-144`) accepts bracketed IPv6, and
  `CookieFile::get` (`src/config.rs:931-938`) reads `.cookie` verbatim
  with `fs::read`. Minimal remote RPC whitelist (12 calls,
  source-audited minimal and verified sufficient for the exercised RPCs
  via per-user `-rpcwhitelist`): `estimatesmartfee`, `getbestblockhash`,
  `getblock`, `getblockchaininfo`, `getblockhash`, `getblockheader`,
  `getnetworkinfo`, `getrawmempool`, `getrawtransaction`,
  `sendrawtransaction`, `submitpackage`, `uptime`.
  `tests/esplora-assertions.nix` pins decoupling, local `prune`
  bypass, `LoadCredential`, bracketed IPv6 `--daemon-rpc-addr`,
  wildcard rejection, and option type checks.
  `checks/shellcheck-services.nix` scans
  `esplora-testnet4-remote-cookie`. `tests/remote-bitcoind.nix`
  verifies Esplora syncing over IPv6 remote RPC with runtime cookie modes
  `0700` and `0600`, no local bitcoind, no secret leaks in unit scripts,
  configs, unit files, or `argv`, and empty-credential rejection.

## Open questions

- How long mainnet takes to index over JSON-RPC, how large each mode's
  index grows there, and how much memory its first pass needs.
- How large mutinynet's full-mode index grows.
- TLS, if a client off the LAN ever needs it.
