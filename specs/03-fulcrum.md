# Spec 03: Fulcrum

## Motivation

Fulcrum is for clients that read the chain through an Electrum server. The
first caller was a wallet built on ldk-node. ldk-node has since dropped its
Electrum source (External evidence), and an ldk-node client without one
uses Esplora (spec 06).

`nixosModules.fulcrum` runs Fulcrum over this repository's bitcoind (spec
02) for clients on the LAN or the host. It runs one instance per network
under `services.lsp.fulcrum.<network>`. It serves mainnet, mutinynet,
testnet4, signet, and regtest for a client's own VM tests.

Rejected:
- Fulcrum 1.12.0.1 and older. They speak Electrum protocol up to 1.5.3.
  ldk-node at `fb63dfe`, which still has an Electrum source, refuses to
  start against a server below 1.6 once it uses zero-fee-commitment
  channels. See `git log --grep 'Electrum 1.6'`.
- An RPC user for local bitcoind. It needs a secret in sops and a whitelist
  of every call Fulcrum makes. The cookie needs neither, and only Fulcrum
  is in its group. Remote bitcoind (`bitcoind.remote`) uses an RPC user
  instead because the cookie cannot cross hosts.
- Peering. Fulcrum treats signet as testnet, so it would dial testnet3's
  Electrum servers, which serve another chain. On mainnet it would query
  public servers and reach out to new ones to build a peer list for
  clients, and ldk-node's Electrum source never asks for that list.

## Behaviour

- `services.lsp.fulcrum.<network>.enable` runs `fulcrum-<network>` from
  `package`. When `bitcoind.remote` is unset (the default), it also turns
  on `services.lsp.bitcoind.<network>` with `txindex`.
- `package` defaults to `packages.fulcrum`, 2.1.4, which speaks protocol
  1.4 to 1.6. When `services.lsp.useVersionLockedPkgs` is `false`, it
  defaults to the host's `pkgs.fulcrum`. A package that a deployment sets
  serves its own version's range; the module checks neither its version nor
  its range. The unit runs the package's `bin/Fulcrum`.
- Fulcrum serves Electrum over plain TCP on `bindAddress:port` (loopback by
  default). Default ports: 50001 (`mainnet`), 60001 (`mutinynet`), 40001
  (`testnet4`), 60601 (`signet`), 60401 (`regtest`). Fulcrum has no TLS,
  WebSocket, admin or stats listener, and peering is off.
- By default (`bitcoind.remote = null`), Fulcrum reaches local bitcoind's
  RPC on `127.0.0.1` with the cookie at bitcoind's `rpc.cookieFile`, as a
  member of `rpc.group`. It reads the cookie again at each reconnect, so a
  restarted bitcoind serves Fulcrum again within seconds.
- With `bitcoind.remote` set (`address`, `port`, `user`, `passwordFile`),
  the module:
  - does not enable local `services.lsp.bitcoind.<network>`
  - drops the `bitcoind-<network>` unit ordering and `rpc.group` membership
  - omits `rpccookie` from `fulcrum.conf`
  - writes `bitcoind = <addr>:<port>`, unbracketed for IPv6 (`::1:port`)
  - loads `passwordFile` (outside the Nix store) via systemd
    `LoadCredential=`
  - passes `RPCUSER` and `RPCPASSWORD` in the environment through a thin
    `ExecStart` wrapper that refuses to start if the credential is empty

  No secret appears in unit scripts, configs, unit files, or `argv`. `user`
  allows letters, digits, `_`, and `-`, and excludes `__cookie__`.
  `address` rejects wildcards (`0.0.0.0`, `::`). The remote bitcoind must
  run unpruned with `txindex = true` and whitelist the 14 RPC calls listed
  under External evidence. HTTP Basic Auth is cleartext, so use it only
  over a trusted private link.
- Its database lives in `/var/lib/fulcrum-<network>`. Because the unit runs
  under a dynamic user, systemd keeps the directory in
  `/var/lib/private/fulcrum-<network>`. The unit requires the mount holding
  that directory, so a host can put the database on another disk by
  mounting it there.
- A mount at `/var/lib/fulcrum-<network>` or below it fails evaluation,
  regardless of its `fileSystems` attribute name. So does a mount below
  `/var/lib/private/fulcrum-<network>`. systemd keeps the first path a
  symlink, and a mount below the private directory escapes
  `RequiresMountsFor`.
- `dbMem` (default unset) sets Fulcrum's cache in MiB (`db_mem`), from
  50 MiB.
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`.
- `bindAddress` accepts IPv4 or non-link-local IPv6 addresses, excluding
  IPv4-mapped IPv6 `::ffff:0:0/96` and unscoped link-local `fe80::/10`
  (spec 02 External evidence). The module formats IPv6 addresses
  unbracketed for Fulcrum (`::1:60001`).
- Evaluation fails when:
  - an interface is named while `bindAddress` is on loopback
  - `firewall.managed` is on (default `true`), `bindAddress` is beyond
    loopback, and `networking.firewall.enable` is off
- Setting `firewall.managed = false` opts out for external firewalls and
  forbids `firewall.interfaces`, as in spec 01.
- Neither `/run` nor `/dev` (including `/dev/shm`, `/dev/mqueue` and
  `/dev/hugepages`) is writable inside the unit. Core dumps are off
  (`LimitCORE=0`), and System V IPC and message queues live in a private
  IPC namespace. Local resolver socket directories are not masked because
  the unit already denies `AF_UNIX`.
- The unit's exposure under `systemd-analyze security` stays at or below
  1.1.

## Failure modes

- bitcoind stops or restarts. Fulcrum keeps running and retries every 5 s.
  Until it reconnects, requests needing bitcoind (such as a broadcast) fail
  with `"Unable to find a good BitcoinD connection"`. Requests answered
  from Fulcrum's database still succeed.
- Fulcrum exits with an error. `Restart=on-failure` starts it again after
  30 s.
- First start, or bitcoind in initial block download. Fulcrum indexes
  blocks as bitcoind receives them, but opens its port only once bitcoind
  leaves IBD and Fulcrum catches up. Until then clients cannot connect.
- `txindex` is enabled on a bitcoind that ran without it. bitcoind builds
  the index in the background, and until it catches up, fetching an older
  confirmed transaction fails. Fulcrum checks for the index once and only
  logs when it is missing.
- The database is lost. Fulcrum indexes the chain again from bitcoind.
- Remote bitcoind is unreachable, or rejects credentials or whitelist calls
  with HTTP 401/403. Fulcrum fails to sync and either retries or exits for
  `Restart=on-failure` every 30 s (inferred, untested). Unreachable
  includes at boot before the network is up, since remote units drop local
  `bitcoind-<network>` ordering without adding `network-online.target`.
- The mount holding the database fails. The unit does not start
  (`"Dependency failed"`), so Fulcrum writes nothing to the disk beneath
  the mount point. `Restart=` does not cover a failed dependency; the unit
  stays down until started again by hand or at the next boot once the mount
  succeeds.

## Boundaries & constraints

The module owns the Fulcrum unit, its configuration and the firewall rule
for its port. It does not own:
- bitcoind (spec 02). When `bitcoind.remote` is unset, the module only
  enables bitcoind and its `txindex`.
- admission. Electrum has no authentication, so `firewall.interfaces` is
  the only access control, and the host decides what reaches them.
- TLS.
- backups. The database is derived from bitcoind's chain.
- the disks. A host mounting another disk at the database directory owns
  that mount and the one beneath it, and must declare both so systemd binds
  the dependency.

While `firewall.managed` is on, the module checks
`networking.firewall.enable`, not what else the host opens. With
`firewall.managed = false`, the host owns all filtering and the module does
not verify it, as in spec 01.

Constraints:
- The transport is plain TCP. Anyone reaching the port sees which addresses
  and transactions a wallet queries and can broadcast through it; anyone on
  the path can withhold or rewrite replies, including a spend. Named
  interfaces must therefore reach only trusted clients.
- Fulcrum treats signet as testnet, so it encodes addresses as testnet's.
- Where bitcoind has no fee estimate, Fulcrum answers `-1`, and ldk-node's
  Electrum source falls back to 1 sat/vB.
- Fulcrum ignores unknown configuration keys silently, so a misspelt key or
  a key unsupported by a deployment-supplied package has no effect and logs
  no error. Without `peering = false`, peering is on.
- Without `dbMem`, Fulcrum's cache is 512 MiB regardless of host RAM.
  Fulcrum sizes default `db_mem` from `/proc/meminfo` (quarter of RAM,
  clamped to 512 MiB–2 GiB), which `ProcSubset=pid` hides, so Fulcrum takes
  the 512 MiB floor. On mutinynet the floor does not slow initial sync
  (inferred; unmeasured with larger `db_mem`). `dbMem` raises the cache
  (e.g. for a hard drive) without exposing `/proc`.
- Default Electrum ports 40001 (`testnet4`), 50001 (`mainnet`), 60001
  (`mutinynet`), 60401 (`regtest`) and 60601 (`signet`) fall inside Linux's
  default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). Hosts reserve them in
  `net.ipv4.ip_local_reserved_ports` or override `port`.

## External evidence

### Fulcrum (`v2.1.4`, `02e22da9`)

- Protocol range 1.4 to 1.6 (`src/ServerMisc.h:30`, checked 2026-11-24).
  Fulcrum 1.12.0.1 tops out at 1.5.3 (`src/ServerMisc.cpp:6-7` in 1.12.0.1's
  own source, as nixpkgs `3457b69a` ships it; checked 2026-11-24).
- Network mapping: `"testnet4"` -> `TestNet4` (`src/BTC.cpp:174`),
  `"signet"` -> `TestNet` (`src/BTC.cpp:176`). Peering loads
  `servers_testnet.json` / `servers_testnet4.json` (`src/PeerMgr.cpp:97-101`,
  checked 2026-11-24 and 2026-12-25).
- Config defaults: unknown keys are ignored (`:11`), usual Electrum ports
  are 50001 TCP / 50002 SSL (60001 / 60002 on testnet; `:112-113`), `tcp`
  defaults to `0.0.0.0:50001` (`:123`), admin and stats default to none
  (`:213`, `:227`), and peering defaults to true, discovering peers and
  announcing itself when `hostname` is set (`:446-463`; all
  `doc/fulcrum-example-config.conf`, checked 2026-11-24).
- Requires bitcoind `txindex` and no pruning (`README.md:34-35`, checked
  2026-11-29).
- Startup and reconnect: waits during bitcoind IBD
  (`src/Controller.cpp:1105-1111,1157-1175,1187-1194`), starts listeners on
  first up-to-date (`:180-200`), checks `txindex` once by fetching tx 1 and
  only logs failure (`:216-256`). Retries bitcoind every 5 s
  (`src/BitcoinD.cpp:938-951`) and rereads the cookie on each reconnect
  (`:967-973`, checked 2026-11-25).
- `db_mem`: default is `clamp(RAM / 4, 512 MiB, 2 GiB)`
  (`src/App.cpp:1328-1333`), reading `/proc/meminfo` and falling back to
  2 GiB total RAM if unreadable (`src/Util.cpp:448-470`, verified in VM
  under `ProcSubset=pid`, 2026-11-25). Explicit `db_mem` rejects values
  below 50 MiB (`src/App.cpp:1316-1327`, `src/Options.h:209-213`); example
  config advises raising it for HDDs (`doc/fulcrum-example-config.conf:693-706`,
  checked 2026-11-29).
- IPv6 and remote RPC (checked 2026-12-25): `--help` documents unbracketed
  `::1:<port>` and `Util::ParseHostPortPair` (`src/Util.cpp:607-632`)
  accepts unbracketed IPv6 `<addr>:<port>`. With `tcp = :::60401`, Fulcrum
  listens on `[::]` IPv6-only: it accepts `::1` and refuses `127.0.0.1`
  (observed in VM, 2026-12-25). Reads `RPCUSER` and `RPCPASSWORD` from the
  environment when `rpccookie`, `rpcuser`, and `rpcpassword` are omitted
  (`src/App.cpp:910-918`).
- Minimal remote RPC whitelist (14 calls, source-audited 2026-12-25;
  `src/BitcoinD.cpp:44-45,1030-1032` uses `help` for slow ping before
  `uptime`): `estimatesmartfee`, `getblock`, `getblockchaininfo`,
  `getblockhash`, `getblockheader`, `getmempoolinfo`, `getnetworkinfo`,
  `getrawmempool`, `getrawtransaction`, `getzmqnotifications`, `help`,
  `sendrawtransaction`, `submitpackage`, `uptime`.
- Answered `blockchain.estimatefee` with `-1` over an offline mutinynet
  bitcoind (2026-11-25).

### Electrum protocol

- `blockchain.transaction.broadcast_package` was "Added in version 1.6"
  (`electrum-protocol.readthedocs.io`, Protocol Methods, checked
  2026-12-23). A zero-fee commitment that pays no fee needs
  `broadcast_package`.

### BOLT 3

- BOLT 3 (`444805d1`, "`shared_anchor` Output (zero_fee_commitments)",
  checked 2026-12-23): the anchor is "spent by anyone to provide incentive
  to mine the transaction, using child-pays-for-parent".

### Bitcoin Core (`v32.1`)

- Accepts below-min-fee-rate broadcasts only inside a package
  (`src/validation.cpp:942-945`, checked 2026-12-23).
- Leaves IBD once the tip is younger than `-maxtipage`
  (`src/validation.cpp:3291-3299`, `src/init.cpp:687-690`) and meets
  `-minimumchainwork` (`src/chain.h:431-437`; zero on custom signet and
  regtest, non-zero on mainnet, `src/kernel/chainparams.cpp:141,487,617`,
  checked 2026-11-29).

### ldk-node

- Dropped its Electrum chain source in `a030ec3` (2026-12-08, "Drop
  support for Electrum chain syncing", deleting `src/chain/electrum.rs`):
  present in `v0.7.1` (2026-10-12), absent in `v0.8.0-rc.1` (2026-12-15;
  checked 2026-12-23).
- `v0.7.1` has no Electrum 1.6 check. In `fb63dfe` (before removal), it
  required Electrum 1.6 when zero-fee-commitment support was required,
  failing with `ChainSourceNotSupported` (`src/chain/electrum.rs:49,350-399`,
  `src/lib.rs:343-364,421-429`, added in `cc37430`, checked 2026-12-23),
  and fell back to 1 sat/vB when fee estimate was missing or lower
  (`src/chain/electrum.rs:819-825`, checked 2026-11-25).
- Neither `ldk-node` (`179b4b2`), `bdk_electrum` (0.24.0), nor
  `electrum-client` (0.25.2) calls `server.peers.subscribe` (checked
  2026-11-29).

### electrs

- Fulcrum documents no regtest port; `electrs` default Electrum ports are
  `40001` (testnet4), `60401` (regtest), and `60601` (signet)
  (`romanz/electrs` `dbf13639` `src/config.rs:205-211`, `a5e1bd6`
  `src/config.rs:517-527`, checked 2026-11-29 and 2026-12-25).

### nixpkgs (`nixos-26.11`, `d33083e7`)

- Ships Fulcrum 2.1.4 built against `rocksdb_9_10` with
  `meta.mainProgram = "Fulcrum"` (`pkgs/by-name/fu/fulcrum/package.nix:38,55,73`,
  checked 2026-12-19).

### systemd (260)

- `PrivateDevices=true` + `ProtectSystem=strict` still allow writes to
  `/dev/shm` and `/dev/mqueue` without `ReadOnlyPaths`, and `PrivateIPC=`
  isolates System V IPC and message queues (spec 01 External evidence,
  checked 2026-11-25).
- `StateDirectory=` adds an implicit `RequiresMountsFor=` on
  `/var/lib/fulcrum-<network>` (`systemd.exec(5)`), which under
  `DynamicUser=` is a symlink and does not bind a dependency on a mount at
  `/var/lib/private/fulcrum-<network>` (verified in VM, checked
  2026-11-29); the module therefore sets `RequiresMountsFor=` on the
  private path directly.
- `systemd.mount(5)` (`What=`) creates a missing bind-mount source
  directory, so an undeclared underlying disk mount silently binds a
  directory on the root disk (verified in VM, checked 2026-11-29).
- `Restart=` applies only when the service process exits, is killed, or
  times out (`systemd.service(5)`, checked 2026-11-29), not when a
  dependency fails.

## Open questions

- How the cache size bears on mainnet's initial sync, measured by its sync
  time.
- TLS, if a client off the LAN ever needs it.
- Untested gap: the 14-call remote RPC whitelist was verified in a VM only
  for the exercised RPCs, not all 14 (for example `sendrawtransaction` and
  `submitpackage` rest on the source audit alone).
