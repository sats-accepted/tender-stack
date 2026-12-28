# Spec 06: Esplora

## Motivation

Upstream ldk-node dropped Electrum (External evidence). An ldk-node
client that moves off Electrum reads the chain through an Esplora REST
server. `nixosModules.esplora` runs Blockstream's electrs over this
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
- Importing blocks from bitcoind's `blk*.dat` files. electrs reads them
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
  External evidence. HTTP Basic Auth is cleartext, so use it only over
  a trusted private link.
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
  unscoped link-local `fe80::/10` (spec 02 External evidence). Naming an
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
  `Restart=on-failure` retries every 30 s (inferred, untested).
- If the index is lost, or `lightMode` changes, electrs indexes the
  chain again from bitcoind. This takes as long as the first start.
- If the host runs out of memory during electrs' first pass, the
  kernel's OOM killer picks a process (on mutinynet it picked electrs),
  and systemd schedules electrs' restart. After a kill during the full
  compaction, a new start kept the blocks already in the index,
  downloaded every header again, and redid the compaction. After a kill
  during the block import, it would resume from the blocks already
  written (inferred, untested). Whether the new start then fits depends
  on the host's sizing.
- Remote bitcoind can be unreachable, or return HTTP 401 or 403 on wrong
  credentials or missing whitelist calls. Unreachable includes boot
  before the network is up, since remote units drop the local
  `bitcoind-<network>` ordering without adding `network-online.target`.
  In these cases electrs fails and `Restart=on-failure` retries every
  30 s (inferred, untested).
- If the mount that holds the index fails, the unit does not start, as
  in spec 03.

## Boundaries & constraints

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

Constraints:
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
  electrs held 2.3 GiB, and 1.7 GiB after a restart.
  A reindex, after a lost index or a `lightMode` switch, starts a new
  database and so runs the same first pass (inferred from the sentinel).
  A restart over a finished index does not.

## External evidence

### Blockstream/electrs

At `Blockstream/electrs` `a5e1bd6ed265`:
- REST paths (checked 2026-12-15): `src/rest.rs:1239-1764`, with
  `POST /txs/package` at `:1686-1747` (since `5e36b935`). electrs
  re-serialises a bitcoind result with status 200 (`:1742-1746`); an RPC
  error becomes 400 `"RPC error"` (`src/daemon.rs:179`,
  `src/errors.rs:16-19`).
- Page sizes (checked 2026-12-15): `MAX_MEMPOOL_TXS = 50` and
  `CHAIN_TXS_PER_PAGE = 25` (`src/rest.rs:54-55, 1418-1435`).
- Networks and ports (checked 2026-12-25): `--network`
  (`src/config.rs:209-213`), `Network::names()` and `From<&str>` include
  `"testnet4"` and `"signet"` (`src/chain.rs:98-106, 166-190`), cookie
  subdirectories `testnet4` and `signet` (`src/config.rs:709-724,
  895-915`), default HTTP ports (`src/config.rs:505-575`, including `3004`
  testnet4 and `3003` signet; this module assigns `3005` to signet to
  avoid mutinynet's `3003`).
- Network magic (checked 2026-12-15): electrs reads `blk*.dat` with
  rust-bitcoin's default signet magic (`src/chain.rs:49-51`);
  `--jsonrpc-import` fetches over RPC instead (`src/bin/electrs.rs:48-61`).
- Cookie and remote RPC (checked 2026-12-25): cookie path is
  `<daemon-dir>/<network subdir>/.cookie`, read verbatim with `fs::read`
  at each connection (`src/config.rs:709-724, 894-939`); `--cookie`
  takes `USER:PASS` (`src/config.rs:203-206`); `str_to_socketaddr`
  accepts bracketed IPv6 (`src/config.rs:137-144`). Minimal remote RPC
  whitelist (12 calls, source-audited): `estimatesmartfee`,
  `getbestblockhash`, `getblock`, `getblockchaininfo`, `getblockhash`,
  `getblockheader`, `getnetworkinfo`, `getrawmempool`,
  `getrawtransaction`, `sendrawtransaction`, `submitpackage`, `uptime`.
- Listeners (checked 2026-12-15 and 2026-12-25): Electrum RPC and
  Prometheus always start (`src/bin/electrs.rs:67, 181-188`). Prometheus
  binds before opening the database (`src/bin/electrs.rs:67-68`,
  `src/metrics.rs:80-104, 143-163`), serving text metrics including
  `process_memory_rss` and `tip_height` on any path. HTTP opens only after
  the first indexing pass returns, serving a partial index if bitcoind's
  tip moved meanwhile (`src/bin/electrs.rs:103-113, 182`).
- Database and modes (checked 2026-12-15): electrs appends the network
  name to `--db-dir` (`src/config.rs:478-481`). `--lightmode` drops raw-tx
  and block-metadata indexes (`README.md:33-40`) and is recorded in the
  database, which refuses the opposite mode (`src/new_index/db.rs:400-417`).
  A database without sentinel `'F'` (a new database has none) runs a full
  compaction and then writes the sentinel (`src/new_index/schema.rs:402-418`,
  `src/new_index/db.rs:198-210`).
- RocksDB and sync knobs (checked 2026-12-15 and 2026-12-25): RocksDB
  keeps up to 100000 open files (`src/new_index/db.rs:102`). Defaults:
  `--db-write-buffer-size-mb` 256 (`size * max_write_buffers(2) *
  3_databases`), `--db-block-cache-mb` 24 (shared),
  `--cache-index-filter-blocks` off (index/filter blocks stay on heap,
  ~18 MB per SST), `--db-parallelism` 2 (converted to `i32` with
  `try_into().expect`), `--initial-sync-batch-size` 250
  (`src/config.rs:91-123, 395-422, 824-828`, `src/new_index/db.rs:111-151`,
  `src/new_index/schema.rs:73-83, 339`,
  `src/new_index/schema/reorg.rs:408`).
- Pruning, IBD, and fees (checked 2026-12-15 and 2026-12-25): refuses
  pruned nodes (`"pruned node is not supported"`) and waits out IBD
  (`src/daemon.rs:1263-1280`). Targets whose `estimatesmartfee` returns
  errors or -1 are omitted from `/fee-estimates`
  (`src/daemon.rs:1829-1849`).
- RPC connection pooling and age (checked 2026-12-15): one main connection
  polled every 5 s (`src/bin/electrs.rs:82-126, 198-213`), also used for
  light-mode client reads (`src/daemon.rs:1433-1443, 1638, 1739`), plus
  one per thread in a `--daemon-parallelism` pool (default 4,
  `src/config.rs:279-283`, `src/daemon.rs:1538-1559`) for blocks,
  mempool, and 28 fee-estimate targets cached 60 s
  (`src/daemon.rs:1652, 1713, 1819-1826`, `src/new_index/query.rs:27,
  35, 303-345`). Broadcasts and package submissions open a connection per
  call and never recycle (`src/daemon.rs:1445-1453`). On connection error,
  electrs sleeps 3 s, reconnects, and retries (`src/daemon.rs:1415-1419`).
  `--daemon-rpc-conn-max-age` (default 0) replaces connections at least
  that old before the next request; open failures retain the old socket
  for 30 s, and handshake errors take the 3 s retry path
  (`src/config.rs:285-291, 590-594`, `src/daemon.rs:50-52, 600-616,
  702-760, 796-820, 1354-1363`).

### ldk-node and Esplora clients

Checked 2026-12-15:
- `ldk-node` dropped Electrum in `a030ec3` (#1278, 2026-12-08, `main` at
  `09dc294`).
- Paths called: `ldk-node` `09dc294` `src/chain/esplora.rs:100, 368,
  491, 523`; `bdk_esplora` `0.22.3` `src/async_ext.rs:189, 222, 338-344,
  452, 516` (pages until `< 25` entries); `lightning-transaction-sync`
  at `rust-lightning` `d7a980641c63` `src/esplora.rs:101, 275-276, 312,
  351, 382`; `esplora-client` `0.12.3` (`603ba6bfb811`) and `0.13.0`
  (`0551af337ed4`) `src/async.rs`.
- Package probe: `ldk-node` maps 404 to `ChainSourceNotSupported` and
  other error statuses to `ConnectionFailed` when zero-fee commitments
  are required (`src/chain/esplora.rs:97-117`, `src/chain/mod.rs:42-54,
  587-603`). Its two transactions spend outputs that no chain has, so the
  probe cannot broadcast anything.
- Fee estimates: `ldk-node` falls back to 1 sat/vB for missing targets
  and refuses an empty response on mainnet
  (`src/chain/esplora.rs:381-400`).

### mempool/electrs

Checked 2026-12-15 at `mempool/electrs` `e55bd2a4a9b5`:
- First page of `/scripthash/:hash/txs` returns up to 50 entries total,
  mempool first (`src/rest.rs:978-1022`, `--rest-default-max-mempool-txs`
  50 in `src/config.rs:254-256`). Paging from an unconfirmed txid skips
  the script's confirmed history (`src/new_index/schema.rs:832-838`,
  inferred from reading).

### Bitcoin Core

Checked 2026-12-15 at Bitcoin Core `v32.1`:
- Custom signet network magic is derived from the signet challenge
  (`src/kernel/chainparams.cpp:531-533`).
- `-rpcservertimeout` defaults to 30 s (0 disables;
  `src/httpserver.h:42`, `src/httpserver.cpp:1165-1183, 1360`): Core
  closes a connection idle longer than this, never one with a request in
  progress. `-rpcmaxconnections` defaults to 16 (`src/httpserver.h:47`,
  `src/httpserver.cpp:1361`).

### Linux

Checked 2026-12-25 (`Documentation/networking/ip-sysctl.rst`):
- With `net.ipv6.bindv6only=0` (Linux default), `bindAddress = "::"` binds
  `*:3002` dual-stack and accepts both IPv6 and IPv4 connections (observed
  in VM).
- All five Esplora HTTP ports (`3000, 3002-3005`) sit below Linux's default
  ephemeral port range (`32768-60999`).

## Open questions

- How long mainnet takes to index over JSON-RPC, how large each mode's
  index grows there, and how much memory its first pass needs.
- How large mutinynet's full-mode index grows.
- TLS, if a client off the LAN ever needs it.
- Untested gap: the remote RPC whitelist VM test never calls `POST /tx`,
  so `sendrawtransaction` over remote RPC rests on the source audit alone.
