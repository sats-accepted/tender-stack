# Spec 06: Esplora

## Motivation

ldk-node clients read the chain through an Esplora REST server once
they stop speaking Electrum, which upstream ldk-node dropped (Evidence).
`nixosModules.esplora` runs Blockstream's electrs over this
repository's bitcoind (spec 02), one instance per network under
`services.lsp.esplora.<network>`, for clients on the LAN or the host.
It serves mainnet and mutinynet, and regtest for a client's own VM
tests. Fulcrum (spec 03) keeps serving Electrum clients alongside it.

Such a client calls three groups of paths on one base URL: its wallet
sync pages a script's history; its channel sync asks by txid and
outpoint; and it broadcasts single transactions and, for zero-fee
commitments, packages, which it probes for at startup.

Rejected:
- mempool's fork of electrs: its first page of a script's history holds
  50 entries, mempool first, and the client pages the chain from that
  page's last txid. With 50 or more unconfirmed transactions to one
  script, that txid is unconfirmed, and the fork skips the script's
  confirmed history (read, not run). A third party paying to a watched
  script can cause it.
- nixpkgs 26.05's `blockstream-electrs`: it links nixpkgs' RocksDB
  10.10.1, while the crate was built for 10.4.2. See the package's
  commit message, `git log --grep "RocksDB 10.4.2"`.
- An RPC user for electrs: its only alternative to a cookie file is
  `--cookie USER:PASS`, a secret on its command line.
- Importing blocks from bitcoind's blk*.dat files: electrs reads them
  with default signet's network magic only, and mutinynet's differs, so
  the module imports over JSON-RPC on every network, which also keeps
  bitcoind's blocks directory closed to electrs.

## Behaviour

- `services.lsp.esplora.<network>.enable` runs `esplora-<network>` from
  `package` and turns on `services.lsp.bitcoind.<network>`. It needs no
  txindex. `package` defaults to `packages.blockstream-electrs`; the
  unit runs the package's `bin/electrs`.
- electrs serves the Esplora REST API over plain HTTP on
  `bindAddress:port`, loopback by default, port 3000 for mainnet, 3003
  for mutinynet and 3002 for regtest. It answers every path an
  ldk-node client calls: tip height and hash, recent blocks, block by
  height, header and status, a transaction, its raw bytes, status,
  merkle-block proof and output spends, a script's history and its
  pages, fee estimates, and `POST /tx` and `POST /txs/package`.
- `POST /txs/package` answers 200 with bitcoind's result, whether or
  not the package was accepted; it answers 400 when bitcoind refuses
  the call itself.
- A script's history comes in pages: the first holds up to 50 mempool
  entries and then up to 25 confirmed ones, and each page after it up
  to 25 confirmed ones older than the txid it names.
- electrs' Electrum and Prometheus listeners cannot be turned off; the
  module binds both to an ephemeral port on 127.0.0.1, so they take no
  port a client or another service knows.
- It imports blocks from bitcoind over JSON-RPC on 127.0.0.1 with the
  cookie at bitcoind's `rpc.cookieFile`, as a member of `rpc.group`,
  through a link the unit makes at each start in its runtime
  directory. It reads the cookie at each connection, so a restarted
  bitcoind, with a new cookie, serves it again.
- `lightMode` (default true) runs electrs' light mode: it leaves raw
  transactions and block metadata out of its index and asks bitcoind for
  them on each request. Each mode's index lives in its own directory,
  `/var/lib/esplora-<network>/light` or `.../full`, below which electrs
  keeps a directory named for its network (`signet` for mutinynet). A
  switch starts a new index beside the old one, a full reindex from
  genesis, and serves once that index is caught up; the old directory
  stays until it is deleted by hand.
- The index lives in `/var/lib/esplora-<network>`, under a dynamic
  user, which systemd keeps in `/var/lib/private/esplora-<network>`.
  The unit requires the mount that holds that directory, so a host can
  put the index on another disk by mounting it there. A mount at
  `/var/lib/esplora-<network>` or below it fails evaluation, and so
  does one below `/var/lib/private/esplora-<network>`, such as a mode's
  directory: the unit would not wait for it, and a mode switch would
  build the new index beside it, on the disk beneath.
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`. Naming an interface while `bindAddress` is on
  loopback fails evaluation, and so does a `bindAddress` beyond loopback
  while `networking.firewall.enable` is off, as in spec 01.
- The unit's exposure under `systemd-analyze security` stays at or below
  1.1.

## Boundaries

The module owns the electrs unit, its command line and the firewall
rule for its port. It does not own:
- bitcoind, which spec 02 owns; the module only turns it on;
- admission: the API has no authentication, so the interfaces named are
  the gatekeeper and the host decides what reaches them;
- TLS;
- backups: the index is derived from bitcoind's chain;
- the disks: a host that mounts another disk at the index directory
  owns that mount, as in spec 03;
- deleting an index left behind by a mode switch.

## Failure modes

- First start, or bitcoind in initial block download: electrs waits
  until bitcoind has left IBD, indexes every block up to bitcoind's tip
  over JSON-RPC, and only then opens its HTTP port, catching up on
  blocks found meanwhile in the background. Until then clients cannot
  connect.
- bitcoind stops or restarts: electrs reconnects with the new cookie and
  follows the chain again.
- electrs exits with an error: `Restart=on-failure` starts it again
  after 30 s.
- `port` is taken on `bindAddress`: electrs fails only when it opens its
  HTTP listener, after its first indexing pass, which on a first start
  can be hours or days after the unit started; it then restarts every
  30 s, each time over the index it has, until the port is free.
- The index is lost, or `lightMode` changes: electrs indexes the chain
  again from bitcoind, which takes as long as the first start.
- The mount that holds the index fails: the unit does not start, as in
  spec 03.

## Constraints

- Plain HTTP. Anyone who reaches the port sees which scripts and
  transactions a wallet asks about, and can broadcast through it. Anyone
  on the path can withhold or rewrite replies, so the interfaces named
  must reach only clients the host trusts.
- Where bitcoind has no fee estimate, `/fee-estimates` omits that
  target, and ldk-node falls back to 1 sat/vB; on mainnet it refuses an
  answer with no estimate at all.
- A 400 from `POST /txs/package` carries "RPC error", not bitcoind's
  message.
- Light mode costs one bitcoind call per transaction a client fetches.

## Evidence

Read 2026-12-15; electrs at Blockstream/electrs a5e1bd6ed265.
- Upstream ldk-node removed its Electrum chain source in a030ec3 "Drop
  support for Electrum chain syncing" (#1278, 2026-12-08), on its main
  branch at 09dc294.
- mempool's fork at mempool/electrs e55bd2a4a9b5: the first page of
  `/scripthash/:hash/txs` takes up to 50 entries in total, mempool
  first, then confirmed ones to fill it (src/rest.rs:978-1022,
  `--rest-default-max-mempool-txs` 50 in src/config.rs:254-256); paging
  the chain from a txid that is not confirmed skips the whole confirmed
  history (src/new_index/schema.rs:832-838, inferred from reading).
- Paths the client calls: ldk-node 09dc294 src/chain/esplora.rs:100,
  368, 491, 523 (package probe, fee estimates, package and single
  broadcast); bdk_esplora 0.22.3 src/async_ext.rs:189, 222, 338, 452,
  516 (`/blocks`, block by height, script history pages, `/tx/:txid`,
  outspend), paging until a page holds fewer than 25 entries
  (:338-344); lightning-transaction-sync at rust-lightning d7a980641c63
  src/esplora.rs:101, 275-276, 312, 351, 382 (tip hash, header and
  status, outspend, merkle-block proof, raw tx). Paths from
  esplora-client 0.12.3 (603ba6bfb811) and 0.13.0 (0551af337ed4)
  src/async.rs.
- ldk-node maps a 404 from the package probe to
  `ChainSourceNotSupported` and any other error status to
  `ConnectionFailed`: src/chain/esplora.rs:97-117, only when zero-fee
  commitments are required (src/chain/mod.rs:587-603). The probe's two
  transactions spend outputs no chain has (src/chain/mod.rs:42-54).
- electrs serves those paths: src/rest.rs:1239-1764, with
  `POST /txs/package` at :1686-1747 (since 5e36b935). A bitcoind result
  is re-serialized with status 200 (:1742-1746); an RPC error becomes
  400 "RPC error" (src/daemon.rs:179, src/errors.rs:16-19).
- Page sizes: `MAX_MEMPOOL_TXS` 50 and `CHAIN_TXS_PER_PAGE` 25
  (src/rest.rs:54-55, 1418-1435).
- Network magic: rust-bitcoin's default signet (src/chain.rs:49-51);
  Bitcoin Core v32.1 derives a custom signet's from its challenge
  (src/kernel/chainparams.cpp:531-533). `--jsonrpc-import` fetches over
  RPC instead (src/bin/electrs.rs:48-61).
- Cookie at `<daemon-dir>/<network subdir>/.cookie`, read at each
  connection (src/config.rs:709-724, 894-939); `--cookie` takes
  `USER:PASS` (src/config.rs:203-206).
- Electrum RPC and Prometheus always start (src/bin/electrs.rs:67,
  181-188); default ports per network: src/config.rs:505-575.
- `--db-dir` gets the network name appended (src/config.rs:478-481);
  `--lightmode` drops the raw-transaction and block-metadata indexes
  (README.md:33-40) and is recorded in the database, which refuses the
  other mode (src/new_index/db.rs:400-417).
- RocksDB keeps up to 100000 files open (src/new_index/db.rs:102).
- electrs refuses a pruned bitcoind and waits out IBD
  (src/daemon.rs:1263-1280); it starts its HTTP listener after its first
  indexing pass returns, serving a partial index if bitcoind's tip moved
  meanwhile (src/bin/electrs.rs:103-113, 182).
- A target bitcoind's `estimatesmartfee` answers with errors or -1 is
  left out of `/fee-estimates` (src/daemon.rs:1829-1849). ldk-node falls
  back to 1 sat/vB where no estimate fits a target, and refuses an
  empty answer on mainnet: ldk-node 09dc294 src/chain/esplora.rs:381-400.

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
  1.1 with `~@resources` filtered, 1.2 without; electrs ran with it.
- electrs creates the directories below `--db-dir` itself: the unit
  makes only `/var/lib/esplora-<network>`, and the test found
  `light/regtest/newindex` (log "opening DB at
  .../light/regtest/newindex/txstore").
- electrs logs "Electrum RPC server running on 127.0.0.1:0 (refusing
  connections at fd 104857 and above)" under `LimitNOFILE=131072`: it
  sizes its Electrum connection ceiling from that limit
  (src/electrum/server.rs:1046, 1310-1316).

## Open questions

- How long mutinynet and mainnet take to index over JSON-RPC, and how
  large each mode's index grows.
- TLS, if a client off the LAN ever needs it.
