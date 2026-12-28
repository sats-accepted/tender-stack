# Spec 03: Fulcrum

## Motivation

Fulcrum is for clients that read the chain through an Electrum server. The
first caller was a wallet built on ldk-node. ldk-node has since dropped its
Electrum source (Evidence), and an ldk-node client without one uses Esplora
(spec 06).

`nixosModules.fulcrum` runs Fulcrum over this repository's bitcoind (spec
02) for clients on the LAN or the host. It runs one instance per network
under `services.lsp.fulcrum.<network>`. It serves mainnet, mutinynet,
testnet4, signet, and regtest for a client's own VM tests.

Rejected:
- Fulcrum 1.12.0.1 and older. They speak Electrum protocol up to 1.5.3.
  ldk-node at fb63dfe, which still has an Electrum source, refuses to start
  against a server below 1.6 once it uses zero-fee-commitment channels. See
  `git log --grep 'Electrum 1.6'`.
- An RPC user for local bitcoind. It needs a secret in sops and a whitelist
  of every call Fulcrum makes. The cookie needs neither, and only Fulcrum is
  in its group. Remote bitcoind (`bitcoind.remote`) uses an RPC user instead
  because the cookie cannot cross hosts.
- Peering. Fulcrum treats signet as testnet, so it would dial testnet3's
  Electrum servers, which serve another chain. On mainnet it would query
  public servers and reach out to new ones to build a peer list for clients,
  and ldk-node's Electrum source never asks for that list.

## Behaviour

- `services.lsp.fulcrum.<network>.enable` runs `fulcrum-<network>` from
  `package`. When `bitcoind.remote` is unset (the default), it also turns on
  `services.lsp.bitcoind.<network>` with `txindex`.
- `package` defaults to `packages.fulcrum`, 2.1.4, which speaks protocol
  1.4 to 1.6. When `services.lsp.useVersionLockedPkgs` is `false`, it
  defaults to the host's `pkgs.fulcrum`. A package that a deployment sets
  serves its own version's range. The module checks neither its version nor
  its range. The unit runs the package's `bin/Fulcrum`.
- Fulcrum serves Electrum over plain TCP on `bindAddress:port`. The address
  is loopback by default. The default port is 50001 for mainnet, 60001 for
  mutinynet, 40001 for testnet4, 60601 for signet and 60401 for regtest.
  Fulcrum has no TLS, WebSocket, admin or stats listener, and peering is
  off.
- By default (`bitcoind.remote = null`), Fulcrum reaches local bitcoind's
  RPC on 127.0.0.1 with the cookie at bitcoind's `rpc.cookieFile`, as a
  member of `rpc.group`. It reads the cookie again at each reconnect. A
  restarted bitcoind has a new cookie, and it serves Fulcrum again within
  seconds.
- With `bitcoind.remote` set (`address`, `port`, `user`, `passwordFile`),
  the module:
  - does not enable local `services.lsp.bitcoind.<network>`
  - drops the `bitcoind-<network>` unit ordering and `rpc.group` membership
  - omits `rpccookie` from `fulcrum.conf`
  - writes `bitcoind = <addr>:<port>`, unbracketed for IPv6 (`::1:port`)
  - loads `passwordFile`, which is outside the Nix store, via systemd
    `LoadCredential=`
  - passes `RPCUSER` and `RPCPASSWORD` in the environment through a thin
    `ExecStart` wrapper that refuses to start if the credential is empty

  No secret appears in unit scripts, configs, unit files, or `argv`. `user`
  allows letters, digits, `_`, and `-`, and excludes `__cookie__`. `address`
  rejects wildcards (`0.0.0.0`, `::`). The remote bitcoind must run unpruned
  with `txindex = true` and whitelist the 14 RPC calls in Evidence. HTTP
  Basic Auth is cleartext, so use it only over a trusted private link.
- Its database lives in `/var/lib/fulcrum-<network>`. The unit runs under a
  dynamic user, so systemd keeps the directory in
  `/var/lib/private/fulcrum-<network>`. The unit requires the mount that
  holds that directory, so a host can put the database on another disk by
  mounting it there.
- A mount at `/var/lib/fulcrum-<network>` or below it fails evaluation,
  regardless of its `fileSystems` attribute name. So does a mount below
  `/var/lib/private/fulcrum-<network>`. systemd keeps the first path a
  symlink, and a mount below the private directory escapes
  `RequiresMountsFor`.
- `dbMem` (default unset) sets Fulcrum's cache in MiB, which is Fulcrum's
  `db_mem`, from 50 MiB.
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`.
- `bindAddress` accepts IPv4 or non-link-local IPv6 addresses. It excludes
  IPv4-mapped IPv6 `::ffff:0:0/96` and unscoped link-local `fe80::/10` (spec
  02 Evidence). The module formats IPv6 addresses unbracketed for Fulcrum
  (`::1:60001`).
- Evaluation fails when:
  - an interface is named while `bindAddress` is on loopback
  - `firewall.managed` is on (default `true`), `bindAddress` is beyond
    loopback, and `networking.firewall.enable` is off
- Setting `firewall.managed = false` opts out for external firewalls and
  forbids `firewall.interfaces`, as in spec 01.
- Neither `/run` nor `/dev` (including `/dev/shm`, `/dev/mqueue` and
  `/dev/hugepages`) is writable inside the unit. Core dumps are off
  (`LimitCORE=0`), and the unit's System V IPC and message queues live in a
  private IPC namespace. Local resolver socket directories are not masked
  because the unit already denies `AF_UNIX`.
- The unit's exposure under `systemd-analyze security` stays at or below
  1.1.

## Boundaries

The module owns the Fulcrum unit, its configuration and the firewall rule
for its port. It does not own:
- bitcoind, which spec 02 owns. When `bitcoind.remote` is unset, the module
  only turns bitcoind and its txindex on.
- admission. Electrum has no authentication, so the named interfaces are the
  only access control, and the host decides what reaches them.
- TLS.
- backups. The database is derived from bitcoind's chain.
- the disks. A host that mounts another disk at the database directory owns
  that mount and the one beneath it. It must declare both, since systemd
  binds a dependency only to a mount it knows.

While `firewall.managed` is on, the module checks
`networking.firewall.enable`, not what else the host opens in that firewall.
With `firewall.managed = false`, the host owns all filtering, and the module
does not verify it, as in spec 01.

## Failure modes

- bitcoind stops or restarts. Fulcrum keeps running and retries every 5 s.
  Until it reconnects, requests that need bitcoind, such as a broadcast,
  fail with "Unable to find a good BitcoinD connection". Requests that
  Fulcrum's database answers still succeed.
- Fulcrum exits with an error. `Restart=on-failure` starts it again after
  30 s.
- First start, or bitcoind in initial block download. Fulcrum indexes blocks
  as bitcoind gets them, but it opens its port only once bitcoind has left
  IBD and Fulcrum has caught up. Until then clients cannot connect.
- txindex is turned on for a bitcoind that ran without it. bitcoind builds
  the index in the background, and until it catches up, fetching an older
  confirmed transaction fails. Fulcrum checks for the index once and only
  logs when it is missing.
- The database is lost. Fulcrum indexes the chain again from bitcoind.
- Remote bitcoind is unreachable, or rejects credentials or whitelist calls
  with HTTP 401/403. Fulcrum fails to sync, and either retries or exits for
  `Restart=on-failure` every 30 s (inferred). Unreachable includes at boot
  before the network is up, since remote units drop local
  `bitcoind-<network>` ordering without adding `network-online.target`.
- The mount that holds the database fails. The unit does not start
  ("Dependency failed"), so Fulcrum writes nothing to the disk beneath the
  mount point. `Restart=` does not cover a failed dependency. The unit stays
  down until it is started again, by hand or at the next boot, once the
  mount succeeds.

## Constraints

- The transport is plain TCP. Anyone who reaches the port sees which
  addresses and transactions a wallet asks about, and can broadcast through
  it. Anyone on the path can also withhold or rewrite replies, including a
  spend. The named interfaces must therefore reach only clients the host
  trusts.
- Fulcrum takes signet for testnet, so it encodes addresses as testnet's.
- Where bitcoind has no fee estimate, Fulcrum answers `-1`, and ldk-node's
  Electrum source then falls back to 1 sat/vB.
- Fulcrum ignores configuration keys it does not know, so a misspelt key
  changes nothing. With the default package, `tests/fulcrum-lan.nix` checks
  the behaviour that each key is there for. If a package that a deployment
  sets does not know a key, the key has no effect and no error appears.
  Without `peering = false`, peering is on.
- Without `dbMem`, Fulcrum's database cache is 512 MiB whatever the host's
  RAM. Fulcrum sizes its default `db_mem` as a quarter of RAM, capped at
  2 GiB, at least 512 MiB. It reads only `/proc/meminfo` for that, and
  `ProcSubset=pid` hides the file, so Fulcrum takes the floor. On mutinynet
  the floor does not slow the initial sync. `dbMem` sizes the cache without
  exposing `/proc`. Fulcrum's example config gives a database on a hard
  drive as the case for raising it.
- The default Electrum ports 40001 (testnet4), 50001 (mainnet), 60001
  (mutinynet), 60401 (regtest) and 60601 (signet) fall inside Linux's
  default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). Hosts either reserve them in
  `net.ipv4.ip_local_reserved_ports` or override `port`.

## Evidence

Read 2026-11-24 and 2026-11-25. Fulcrum at v2.1.4 (02e22da9).
- Protocol range 1.4 to 1.6: src/ServerMisc.h:30. nixpkgs 3457b69a's
  1.12.0.1 tops out at 1.5.3: its src/ServerMisc.cpp:6-7. nixpkgs
  nixos-26.11 (d33083e7) ships Fulcrum 2.1.4 built against `rocksdb_9_10`
  with `meta.mainProgram = "Fulcrum"`
  (`pkgs/by-name/fu/fulcrum/package.nix:38,55,73`, checked 2026-12-19).
- Electrum's `blockchain.transaction.broadcast_package` was "Added in
  version 1.6" (electrum-protocol.readthedocs.io, Protocol Methods,
  2026-12-23). A zero-fee commitment that pays no fee needs it. BOLT 3 at
  444805d1, "`shared_anchor` Output (zero_fee_commitments)", has the anchor
  "spent by anyone to provide incentive to mine the transaction, using
  child-pays-for-parent". Bitcoin Core v32.1 takes a client's broadcast
  below the mempool's minimum fee rate only inside a package
  (src/validation.cpp:942-945, read 2026-12-23).
- ldk-node removed its Electrum source in a030ec3 "Drop support for Electrum
  chain syncing" (2026-12-08): "Nodes previously syncing via Electrum need
  to switch to an Esplora or Bitcoin Core chain source." Its tag v0.7.1
  (2026-10-12) still has src/chain/electrum.rs, and v0.8.0-rc.1 (2026-12-15)
  does not (read 2026-12-23). The ldk-node entries below cite commits that
  still had the source.
- ldk-node checks the negotiated protocol against 1.6 and fails with
  `ChainSourceNotSupported` when zero-fee-commitment support is required:
  lightningdevkit/ldk-node fb63dfe src/chain/electrum.rs:49, 350-399,
  src/lib.rs:343-364,421-429. The check came in cc37430 (2026-10-22). v0.7.1
  has none (2026-12-23).
- ldk-node falls back to 1 sat/vB when an estimate is missing or lower:
  ldk-node fb63dfe src/chain/electrum.rs:819-825. Fulcrum answered
  `blockchain.estimatefee` with `-1` over an offline mutinynet bitcoind,
  2026-11-25.
- Fulcrum maps Core's chain `signet` to testnet: src/BTC.cpp:176. With
  peering on, a testnet server loads `servers_testnet.json`:
  src/PeerMgr.cpp:97-99.
- Unknown keys are ignored, `tcp` defaults to `0.0.0.0:50001`, admin and
  stats default to none, and peering defaults to true:
  doc/fulcrum-example-config.conf: 11,123,213,227,454. 50001 and 60001 are
  the usual mainnet and testnet TCP ports: :112-113. Peering queries other
  servers for their peer list and reaches out to new ones, so the server can
  answer clients that ask for one. Announcing itself also needs `hostname`:
  :446-463. Neither ldk-node 179b4b2's src/ nor bdk_electrum 0.24.0 nor
  electrum-client 0.25.2 makes a `server.peers.subscribe` call (2026-11-29).
- Fulcrum needs bitcoind's txindex and no pruning: README.md:34-35
  (2026-11-29).
- Mainnet's genesis block is
  000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f
  (spec 02's Evidence). `tests/fulcrum-mainnet.nix` hashes the header that
  Fulcrum serves at height 0 and finds that hash, on 127.0.0.1 alone
  (2026-11-29).
- Fulcrum documents no regtest port. 60401 is electrs' default Electrum port
  for regtest (romanz/electrs dbf13639 src/config.rs:205-211, 2026-11-29).
  On regtest, with no minimum chain work, bitcoind leaves IBD once a block
  younger than `-maxtipage` is mined (above). `tests/fulcrum-regtest.nix`
  mines one, Fulcrum serves it at height 1 over regtest's genesis block
  (spec 02's Evidence), and Fulcrum then follows a second to height 2.
- Fulcrum waits while bitcoind reports height 0 in IBD
  (src/Controller.cpp:1105-1111), downloads blocks while behind bitcoind's
  height (:1187-1194), retries once caught up while bitcoind is still in IBD
  (:1157-1175), and starts its listeners on its first up-to-date
  (:180-200).
- It checks txindex once, on its first up-to-date, by fetching transaction
  1, and only logs a failure: src/Controller.cpp:216-256.
- It retries bitcoind every 5 s (src/BitcoinD.cpp:938-951) and reads the
  cookie again on each reconnect (:967-973). `tests/fulcrum-lan.nix`
  restarts bitcoind and sees a broadcast reach it again.
- Bitcoin Core v32.1 leaves IBD once the tip is younger than `-maxtipage`
  (src/validation.cpp:3291-3299, src/init.cpp:687-690).
  `tests/fulcrum-lan.nix` raises it so an offline node at genesis is not in
  IBD. The tip must also carry `-minimumchainwork` (src/chain.h:431-437),
  which is zero on a custom signet and on regtest and far above genesis on
  mainnet (src/kernel/chainparams.cpp:487,617, 141). So
  `tests/fulcrum-mainnet.nix` sets both (2026-11-29). Without it, Fulcrum
  logged "bitcoind is still downloading headers" for 15 minutes.
- A unit under `PrivateDevices=true` and `ProtectSystem=strict` still writes
  the host's `/dev/shm` and `/dev/mqueue` unless they are listed in
  `ReadOnlyPaths`, and `PrivateIPC=` covers System V IPC and message queues:
  spec 01's Evidence, 2026-11-25. `tests/fulcrum-lan.nix` tries to write
  both inside the unit and sees "Read-only file system".
  `tests/fulcrum-regtest.nix` (2026-12-25) uses `nsenter` to verify
  `LimitCORE == 0` and `"Read-only file system"` on `/run`, `/dev/shm`,
  `/dev/mqueue` and `/dev/hugepages` (when present).
- Without `db_mem`, Fulcrum sets its cache to the smaller of 2 GiB and a
  quarter of total RAM, and no less than 512 MiB: src/App.cpp:1328-1333.
  Total RAM comes from `/proc/meminfo`, and when the file cannot be opened
  Fulcrum takes it as 2 GiB: src/Util.cpp:448-470. On an 8 GiB VM, Fulcrum
  logged "DB memory: 512.00 MiB" under this module and "DB memory: 1986.19
  MiB" with `ProcSubset=all`, 2026-11-25.
- `StateDirectory=` adds an implicit `RequiresMountsFor=` on its path
  (systemd.exec(5), Implicit Dependencies, systemd 260). Under
  `DynamicUser=`, that path is the symlink `/var/lib/fulcrum-<network>`. The
  unit showed `RequiresMountsFor=/var/lib/fulcrum-mainnet` and no dependency
  on a mount at `/var/lib/private/fulcrum-mainnet`, so it started without
  that mount (VM, 2026-11-29). The module lists the private path itself.
- systemd creates a bind mount's missing source as a directory
  (systemd.mount(5), `What=`). In the VM (2026-11-29), a bind whose source's
  disk had no mount unit that systemd knew (masked) got no dependency on
  that disk and bound a directory of the root disk.
  `tests/fulcrum-mainnet.nix` binds a directory of a second disk over the
  database directory and finds the database there. With that disk's mount
  broken, the start fails with "Dependency failed" and the mount point stays
  empty. Without the module's `RequiresMountsFor`, the start succeeds and
  the test fails.
- `Restart=` acts when "the service process exits, is killed, or a timeout
  is reached" (systemd.service(5), systemd 260), and a unit whose dependency
  failed starts no process.
- `tests/fulcrum-assertions.nix` (2026-12-25) verifies that evaluation fails
  for mounts at `/var/lib/fulcrum-<network>` (by attribute name or by
  `mountPoint` under a custom attribute name), below
  `/var/lib/fulcrum-<network>/`, and below
  `/var/lib/private/fulcrum-<network>/`. Mounts at
  `/var/lib/private/fulcrum-<network>` (by attribute name or custom
  attribute name) pass.
- A `db_mem` key replaces that sizing, in MiB, and Fulcrum refuses a value
  below 50 MiB: src/App.cpp:1316-1327, src/Options.h:209-213. Its example
  config advises raising it for a database on a hard drive
  (doc/fulcrum-example-config.conf:693-706). Read 2026-11-29.
  `tests/fulcrum-mainnet.nix` sets `dbMem = 256` and sees "DB memory: 256.00
  MiB". `tests/fulcrum-lan.nix` leaves it unset on an 8 GiB VM, where a
  readable `/proc/meminfo` would give 2 GiB, and sees 512.00.
- A host's first mutinynet sync ran from 2026-11-26 to 2026-11-27, with
  bitcoind syncing alongside. Fulcrum logged "Block height 3624477,
  up-to-date" and opened its listener 33 h 37 min after its unit started.
  Its log showed 29.4 to 29.8 blocks/s in the first minutes and at 48.9%
  (height 1,772,000), and the whole sync averages 30.0. It used 633 s of CPU
  in its first 16.5 h, about 1% of one core. Its database was 578 MiB at
  48.9% and 2.6G at the tip (`du -sh`, 2026-11-29). Inference: the second
  half kept the first half's rate while the database grew past the 512 MiB
  cache, and the first half left the CPU near idle. So a wait per block
  (fetching it over RPC or writing it, not measured) bounds the sync, not
  the cache.
- Read 2026-12-25: Fulcrum 2.1.4 `--help` documents unbracketed
  `::1:<port>` for IPv6. `tests/fulcrum-assertions.nix` pins
  `tcp = ::1:60001`. `tests/ipv6-listeners.nix` verifies `fulcrum-regtest`
  answering `server.version` on `[::1]:60401`. On `bindAddress = "::"`
  (`tcp = :::60401`), it observes an IPv6-only socket (`[::]:60401`,
  accepting `[::1]` and refusing `127.0.0.1`).
- Checked 2026-12-25: Fulcrum v2.1.4 maps `"testnet4"` to `TestNet4`
  (`src/BTC.cpp:174`) and `"signet"` to `TestNet` (`src/BTC.cpp:176`). It
  loads `servers_testnet4.json` only when peering is enabled
  (`src/PeerMgr.cpp:100-101`, unused with `peering = false`). `electrs`
  `a5e1bd6` uses default Electrum ports `40001` for testnet4 and `60601` for
  signet (`src/config.rs:517-527`). `tests/fulcrum-assertions.nix` pins
  default ports `40001` and `60601`, and `checks/flake-assertions.nix`
  verifies `fulcrum-testnet4` and `fulcrum-signet` configs alongside every
  other module with zero TCP port collisions.
- Verified 2026-12-25: Fulcrum v2.1.4 reads `RPCUSER` and `RPCPASSWORD` from
  the environment when `rpccookie`, `rpcuser`, and `rpcpassword` are omitted
  (`src/App.cpp:910-918`), and `Util::ParseHostPortPair`
  (`src/Util.cpp:607-632`) accepts unbracketed IPv6 `<addr>:<port>`.
- Verified 2026-12-25: the minimal remote RPC whitelist has 14 calls. It was
  source-audited as minimal and verified as sufficient for the exercised
  RPCs via per-user `-rpcwhitelist`. `src/BitcoinD.cpp:44-45,1030-1032` uses
  `help` for its slow ping before probing `uptime`. The calls are
  `estimatesmartfee`, `getblock`, `getblockchaininfo`, `getblockhash`,
  `getblockheader`, `getmempoolinfo`, `getnetworkinfo`, `getrawmempool`,
  `getrawtransaction`, `getzmqnotifications`, `help`, `sendrawtransaction`,
  `submitpackage`, `uptime`.
- Verified 2026-12-25: `tests/fulcrum-assertions.nix` pins decoupling,
  `LoadCredential`, unbracketed IPv6 `bitcoind =`, omitted `rpccookie`,
  wildcard rejection, and option type checks. `checks/shellcheck-services.nix`
  scans `fulcrum-testnet4-start`. `tests/remote-bitcoind.nix` verifies
  Fulcrum syncing over IPv6 remote RPC with no local bitcoind, no secret
  leaks in unit scripts, configs, unit files, or `argv`, and
  empty-credential rejection.

## Open questions

- How the cache size bears on mainnet's initial sync, measured by its sync
  time.
- TLS, if a client off the LAN ever needs it.
