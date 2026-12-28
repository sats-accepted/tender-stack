# Spec 02: bitcoind

## Motivation

bitcoind is the chain source for this repository's services and their
clients. The first client was an Electrum server, for a wallet that spoke
Electrum at the time. A later one is an LDK Server node that reads
bitcoind's RPC directly.

`nixosModules.bitcoind` runs one bitcoind per network under
`services.lsp.bitcoind.<network>`. It builds on nixpkgs'
`services.bitcoind`, whose instance name sets the unit, user and data
directory. It runs mainnet, mutinynet, testnet4, default signet, and
regtest for a client's own VM tests.

Rejected:
- Stock Bitcoin Core for mutinynet. Mutinynet's 30 s blocks change the
  retarget interval, which is consensus, so stock Core rejects its chain.
- Bitcoin Inquisition 29, the base of the newest upstream copy of the
  block-time patch. Following mutinynet does not need its soft forks, and
  Inquisition trails Core's releases. See the package's commit message,
  `git log --grep signetblocktime`.
- Inbound peers by default. They need a firewall port, and an
  outbound-only node syncs the same chain. `p2p.listen` stays off
  (`-listen=0`) unless a host opts in explicitly.
- A unit of the module's own. Because the module and nixpkgs'
  `services.bitcoind` both use nixpkgs' instance layout, any host that
  already runs `services.bitcoind` keeps its data directory when it moves
  to this module.
- nixpkgs' cached Core with `-disablewallet` for mainnet. It would spare a
  local build of Core at each nixpkgs bump, but it would ship the wallet
  code and leave its absence to a flag.
- An option where the deployment names its build's flavour (stock or
  patched). The claim would sit apart from the build it describes, and
  nothing would check that they agree. The build's own `passthru` travels
  with it through `override` and `overrideAttrs`.

## Behaviour

Each `services.lsp.bitcoind.<network>.enable` runs `bitcoind-<network>`
using `services.lsp.bitcoind.<network>.package`:

| Network | Default package | Chain flag | `rpc.port` (read-only) | Default `p2p.port` |
| --- | --- | --- | --- | --- |
| `mainnet` | `packages.bitcoind` | none | 8332 | 8333 |
| `mutinynet` | `packages.bitcoind-mutinynet` | `-signet` | 38332 | 38333 |
| `testnet4` | `packages.bitcoind` | `-testnet4` | 48332 | 48333 |
| `signet` | `packages.bitcoind` | `-signet` | 58332 | 58333 |
| `regtest` | `packages.bitcoind` | `-regtest` | 18443 | 18444 |

- `mainnet` uses Core's mainnet defaults (DNS seeds, data at the top of the
  data directory). `mutinynet` sets mutinynet's challenge, a 30 s block
  time, its seed peer as `-addnode`, and no DNS seeds. `testnet4` and
  `signet` run Core's public networks. `regtest` is a private chain with no
  peers that starts at genesis and is mined through RPC.
- Core's default signet RPC and P2P ports are 38332 and 38333, which
  mutinynet holds here, so `signet` uses 58332 and 58333 and both can run
  side by side. Because `rpc.port` is read-only, a local signet client
  passes `-rpcport=58332`.
- When `services.lsp.useVersionLockedPkgs` is `false`, both default
  packages build from the host's `pkgs`. Mutinynet's Core 32.1 assertion is
  evaluated lazily, only when mutinynet's package is forced. Runtime
  helpers (`openssl` and `iproute2`) always come from the host's `pkgs`.
- While `mutinynet` is enabled, its `package` must declare
  `passthru.lsp.signetBlockTime`. Evaluation fails, naming the option, for
  a package that does not, because Core without the patch refuses the flag
  and every start would fail. A package without `passthru.lsp` declares no
  capability. Mainnet, testnet4, signet and regtest take any build.
- By default bitcoind accepts no inbound peers (`-listen=0`) and makes
  outbound connections only.
- Setting `p2p.listen = true` opts into inbound P2P on `p2p.port`. It
  passes `-listen=1 -listenonion=0 -natpmp=0`, which explicitly disables
  Core's default PCP/NAT-PMP router port mapping.
- `p2p.bind` defaults to empty, which lets Core bind every interface and
  its default `127.0.0.1:(p2p.port + 1)` onion port, even with
  `-listenonion=0`. An explicit `p2p.bind` skips that extra loopback
  listener.
  - The module passes each address as `-bind`, with IPv6 bracketed.
  - It deduplicates and collapses addresses per address family. `0.0.0.0`
    or `::` replaces the other entries in its family, without adding
    loopback automatically.
  - It waits up to 60 s for explicit non-loopback addresses, matched per
    family, along with those of `rpc.bind`. The wait clears IPv6 DAD.
- `p2p.firewall.interfaces` (default empty) opens `p2p.port` when
  `p2p.listen` is on. Evaluation fails if any of these holds:
  - `p2p.firewall.interfaces` or `p2p.bind` is set with `p2p.listen` off.
  - `p2p.listen` binds beyond loopback while `p2p.firewall.managed`
    (default `true`) is on and `networking.firewall.enable` is off.
  - `p2p.firewall.interfaces` is set with `p2p.firewall.managed = false`.
  - `p2p.firewall.interfaces` is set while `p2p.bind` is loopback only.
- `dbCache` (default `null`, `4..16384` MiB) passes `-dbcache`.
- `prune` (default `null`, at least `550` MiB) passes `-prune` for
  automatic block pruning. Evaluation fails if both `prune` and `txindex`
  are enabled.
- `proxy` (default `null`, `ipv4:port` or `[ipv6]:port`, non-link-local
  and non-IPv4-mapped) passes `-proxy` and `-listenonion=0`.
- RPC listens on loopback, `127.0.0.1` and `::1`, at `rpc.port`.
- `rpc.bind` (default none) adds IPv4 or non-link-local IPv6 addresses that
  RPC and REST listen on, excluding IPv4-mapped IPv6 `::ffff:0:0/96` and
  unscoped link-local `fe80::/10`.
- `rpc.allowFrom` adds the IPv4 or IPv6 addresses or CIDR subnets that RPC
  and REST accept besides loopback. It excludes `::ffff:0:0/96` and still
  allows `fe80::/10`. Evaluation requires both `rpc.bind` and
  `rpc.allowFrom`, or neither.
- Loopback (`127.0.0.1` and `[::1]`) stays bound for RPC, deduplicated per
  address family. Start waits up to 60 s for each explicit non-loopback
  address to appear without `tentative` or `dadfailed` flags
  (`ip -o addr show to "$address" -tentative -dadfailed`), then fails.
- Wildcards are handled per address family because Core sets `IPV6_V6ONLY`
  on IPv6 listeners:
  - `0.0.0.0` replaces `127.0.0.1` and other IPv4 entries, and no IPv4
    address is awaited.
  - `::` replaces `[::1]` and other IPv6 entries, and no IPv6 address is
    awaited.
  - A wildcard in one family never suppresses the wait for explicit
    non-loopback addresses in the other family.
- Clients authenticate with the cookie at `rpc.cookieFile`,
  `/run/bitcoind-<network>/cookie`, written anew at each start. Its
  directory is mode `0750`, owned by the unit's user and `rpc.group`
  (`bitcoind-<network>-rpc`), so only group members reach the cookie. The
  file itself is readable by all (`-rpccookieperms=all`). `rpc.port`,
  `rpc.cookieFile` and `rpc.group` are read-only, for clients to read.
- Each enabled network installs `bitcoin-cli-<network>`: the package's
  `bitcoin-cli` with `-noconf`, `-rpcconnect=127.0.0.1`, the network's
  `-rpcport`, `-rpccookiefile` and chain flag, so no `bitcoin.conf` is
  read. When root runs it, it clears the environment except
  `HOME=/var/empty` and runs as the unit's user. Any other caller runs as
  themselves and needs `rpc.group`. Caller arguments follow the pinned
  flags and can override them.
- `rpc.users.<name>` (default none) adds a password-authenticated RPC user
  restricted to its `calls`; any other call gets HTTP 403. The cookie user
  keeps every call. Names take only letters, digits, `_` and `-`, and must
  not be `__cookie__` (enforced at evaluation).
- A user's password is given as exactly one of `passwordHMAC` (Core's
  `<salt>$<hmac>`) or `passwordFile` (outside the Nix store, read by root,
  ignoring trailing newlines), enforced at evaluation.
- For `passwordFile` users, a privileged `ExecStartPre` step writes each
  user's `rpcauth` line with a fresh random salt to `rpcauth.conf` beside
  the cookie, mode `0600` owned by the unit's user, included from
  `bitcoin.conf`. A user whose file is missing, unreadable or empty gets no
  line, the step logs which user and why, and bitcoind starts and answers
  that user with HTTP 401.
- `txindex` (default off) keeps an index of every transaction.
- `rest.enable` (default off) serves Core's read-only unauthenticated REST
  interface under `/rest/` on the RPC port and its binds.
- `blocksDir` (default unset) moves block and undo files to
  `<blocksDir>/<chain subdirectory>/blocks` (`<blocksDir>/blocks` on
  mainnet). Chain state, block index and indexes stay in the data
  directory. The unit requires the mount holding `blocksDir`.
- There is no wallet by default. A package declaring `passthru.lsp.noWallet`
  is taken to be built without one. While `wallet` is off (the default), the
  unit passes `-disablewallet` for every other package; Core then loads no
  wallet and answers wallet RPCs with "Method not found".
- Both default packages declare `passthru.lsp.noWallet` true only while
  some entry of their `cmakeFlags` names `ENABLE_WALLET` and every such
  entry is `-DENABLE_WALLET:BOOL=FALSE`. A rebuild with the wallet via
  `override` or `overrideAttrs` therefore receives `-disablewallet` while
  `wallet` is off.
- Turning `wallet` on omits `-disablewallet` so a wallet-enabled build
  serves wallet RPCs to cookie clients and to `rpc.users` whose `calls`
  include them. While the network is enabled, evaluation fails if `package`
  declares `passthru.lsp.noWallet`, naming the wallet-enabled rebuild as
  the fix.
- The unit is `Type=notify` (active once chain state is loaded), with no
  start timeout and a ten-minute stop timeout.
- Inside the unit, `/run` and `/dev` (including `/dev/shm`, `/dev/mqueue`
  and `/dev/hugepages`) are read-only, except the cookie directory, which
  is in `ReadWritePaths`. Core dumps are off (`LimitCORE=0`), and
  System V IPC and message queues live in a private IPC namespace. The
  privileged `+` `ExecStartPre` commands (`awaitBinds` and `writeAuth`)
  export `HOME=/var/empty`. Local resolver socket directories are not
  masked because bitcoind performs DNS and peer resolution.
- The unit's exposure under `systemd-analyze security` stays at or below
  1.4.

## Failure modes

- bitcoind exits with an error. nixpkgs' `Restart=on-failure` starts it
  again after 30 s, keeping it under systemd's default start limit (five
  starts in ten seconds) so it retries until the fault clears.
- bitcoind hangs while loading chain state, for instance on a failing disk.
  With no start timeout, the unit stays activating and never fails, and
  clients ordered after it never start. The operator sees it in
  `systemctl status`, not in `systemctl --failed`.
- Mutinynet's seed peer is down on first start. With DNS seeds off and an
  empty address book, the node finds no peers and stays at height 0 until
  the seed returns. Once synced, it keeps peer addresses learned from the
  network.
- The cookie directory is missing, or bitcoind cannot write it. bitcoind
  fails to start and retries as above. `/run` empties at each boot, and
  systemd-tmpfiles recreates the directory at boot and activation.
- `blocksDir` is missing. systemd cannot set up the unit's mount namespace
  and fails the start (`226/NAMESPACE`) before bitcoind runs, so no block
  files land anywhere else. It retries as above.
- An `rpc.bind` or `p2p.bind` address is not assigned yet. Start fails
  after 60 s and retries as above, waiting 60 s each attempt. An unassigned
  `p2p.bind` address blocks the whole unit, including RPC clients. If an
  IPv6 address is present but stuck in `tentative` or `dadfailed` after
  60 s, the wait fails with
  `"$address is still tentative or dadfailed after 60 s; not starting without it"`
  instead of
  `"no interface has $address after 60 s; not starting without it"`.
  Clients ordered after the unit wait with it; without the wait, Core would
  start on loopback alone.
- A user's `passwordFile` is missing, unreadable or empty. bitcoind starts
  without that user so other clients keep their chain, answering that user
  with HTTP 401 until bitcoind restarts after the file appears. Nothing
  restarts bitcoind when the file appears, and a client restart does not
  help; the deployment must order secret creation before
  `bitcoind-<network>`.
- The data directory is lost. The node resyncs from peers. With `wallet`
  off, no state is unique to the data directory. With `wallet` on, it holds
  the wallet's keys, which are found nowhere else; whatever they control is
  lost unless the deployment backs up the wallet, which the module does not
  do.
- With `wallet` on, bitcoind restarts with only the wallets named in its
  settings loaded. A wallet created with `createwallet` stays unloaded
  after a restart unless created with `load_on_startup`; the client loads
  it with `loadwallet`.
- Unsetting `prune` after blocks have been pruned does not restore deleted
  blocks. Core requires a reindex with re-download. The `esplora`, `rgs`,
  and P2P-gossip `ldk-server` assertions check `prune == null` at
  evaluation time only, so they pass in that state.

## Boundaries & constraints

The module owns the bitcoind unit, its flags and its hardening. It does not
own:
- The disks. The data directory lives where nixpkgs puts it,
  `/var/lib/bitcoind-<network>`, and the host creates, owns and mounts
  `blocksDir`.
- Any client. A client joins `rpc.group` or enables `txindex` or
  `rest.enable` itself. An RPC user or a bind beyond loopback arrives with
  the client that needs it.
- A user's `passwordFile`. The host or client creates it; the module only
  reads it.
- The firewall for RPC. The module opens no RPC port. A host that sets
  `rpc.bind` admits its clients in its own firewall, and Core closes
  connections from outside `rpc.allowFrom` without an HTTP reply. For
  inbound P2P, the module opens `p2p.port` only on `p2p.firewall.interfaces`
  when `p2p.listen` is on, and checks `networking.firewall.enable` while
  `p2p.firewall.managed` is on.

nixpkgs' `services.bitcoind.<network>` belongs to the module; configuring
it directly is outside this spec. The module assumes internet reachability
and that mutinynet's seed peer answers on first start.

Constraints:
- A network joins as an entry with its default package, required package
  capabilities, flags, RPC port and default P2P port.
- Mutinynet runs without Inquisition's soft forks: it accepts every block
  an Inquisition node accepts but enforces fewer rules and does not relay
  transactions using Inquisition opcodes.
- Every member of `rpc.group` can call every RPC, including `stop`, because
  no whitelist covers `__cookie__`. A client that should have less gets an
  entry in `rpc.users`.
- A user's `passwordHMAC` lands in the world-readable Nix store in
  `bitcoin.conf`, so its password must be long and random. A `passwordFile`
  user's HMAC stays in `/run`, out of the store.
- REST takes no credentials, so with `rest.enable` every local user reads
  it regardless of `rpc.group`; only RPC binds and `rpc.allowFrom` restrict
  access.
- `-signetblocktime` above the two-week retarget timespan makes the retarget
  interval zero and causes division by zero in Core. The module fixes it at
  30.
- Mutinynet's data directory with `txindex` takes about 14 GiB (about
  10.9 GiB block and undo files; measured at height 3,622,486, late
  2026-11).
- RPC ports 38332 (mutinynet), 48332 (testnet4) and 58332 (signet) fall
  inside Linux's default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). Because `rpc.port` is read-only, hosts
  reserve them in `net.ipv4.ip_local_reserved_ports`.
- Default P2P ports 38333 (mutinynet), 48333 (testnet4) and 58333 (signet),
  and their default onion ports (`p2p.port + 1` when `p2p.bind` is empty),
  also fall inside 32768-60999; hosts reserve them in
  `net.ipv4.ip_local_reserved_ports` or override `p2p.port`.

## External evidence

### Bitcoin Core (v32.1) and mutinynet fork (`amackillop/bitcoin` `98946bed9e20`)

- Chain parameters and ports:
  - Mainnet: genesis `000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f` (`src/kernel/chainparams.cpp:160`), RPC port 8332, empty subdir (`src/chainparamsbase.cpp:44`; checked 2026-11-26), P2P port 8333 (`src/kernel/chainparams.cpp:153`; checked 2026-12-25).
  - Testnet4 (checked 2026-12-25): `-testnet4` (`src/chainparamsbase.cpp:21,47-50`), RPC port 48332, P2P port 48333 (`src/kernel/chainparams.cpp:385`).
  - Signet (checked 2026-12-25): `-signet` (`src/chainparamsbase.cpp:23,47-50`), default RPC port 38332 and P2P port 38333 (`src/kernel/chainparams.cpp:535`; held by mutinynet here, so signet uses 58332/58333).
  - Regtest: `-regtest`, genesis `0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206` (`src/kernel/chainparams.cpp:633`), RPC port 18443, subdir `regtest` (`src/chainparamsbase.cpp:52`), `generatetodescriptor` accepts checksum-less descriptors such as `raw(51)` (`src/rpc/mining.cpp:215-218`; checked 2026-11-27); P2P port 18444 (`src/kernel/chainparams.cpp:624`; checked 2026-12-25).
  - Network flag selection: `src/common/args.cpp:936-942` (checked 2026-12-25).
- `-signetblocktime` sets `consensus.nPowTargetSpacing` for custom signets (`benthecarman/bitcoin` `2fda7bfc027e`, ported to v32.1 in `amackillop/bitcoin` `98946bed9e20`, `src/chainparams.cpp`, `src/kernel/chainparams.cpp`, checked 2026-11-24). Retarget interval is `nPowTargetTimespan / nPowTargetSpacing`, used as modulo divisor (`src/consensus/params.h:130`, `src/pow.cpp:20`, checked 2026-11-24).
- Unknown CLI parameters fail argument parsing with `"Invalid parameter %s"` (`src/common/args.cpp:230-236`) and abort start (`src/bitcoind.cpp:120-122`, checked 2026-12-13).
- Relay policy discourages upgradable NOPs and `OP_SUCCESS` (`src/policy/policy.h:121,130`, checked 2026-11-24).
- Wallet handling:
  - `-disablewallet` logs ignored `-wallet` args (`src/wallet/init.cpp:85-93`), constructs no wallet loader (`:103-112`), leaving wallet RPCs unregistered and returning `-32601` `"Method not found"` (`src/init.cpp:1592-1594,1640-1644,2004-2008`, `src/wallet/interfaces.cpp:545-558`, `src/rpc/server.cpp:876`, `src/rpc/protocol.h:57`, checked 2026-12-13).
  - No-wallet builds compile `src/dummywallet.cpp` (`src/CMakeLists.txt:283-284`), which still accepts `-disablewallet` as a hidden argument (`src/dummywallet.cpp:27-53`, `src/common/args.cpp:686-691`, checked 2026-12-13).
  - Startup loads only wallets in the `wallet` setting, which `createwallet`/`loadwallet` persist only when `load_on_startup` is true (`src/wallet/load.cpp:81,123`, `src/wallet/rpc/wallet.cpp:367`, checked 2026-12-15).
- RPC, REST, auth and CLI:
  - RPC binds `127.0.0.1` and `::1` by default (`src/init.cpp:737`), always admits `127.0.0.0/8` and `::1` (`src/httpserver.cpp:96-108`), ignores `-rpcbind` without `-rpcallowip` (`src/httpserver.cpp:213-237`, `src/init.cpp:735,737`), and starts if any single bind succeeds (`src/httpserver.cpp:1363-1386`, checked 2026-11-27).
  - IPv6 listeners set `IPV6_V6ONLY` (`src/httpserver.cpp:750`). A duplicate port bind logs a warning and is skipped (`:771-776,1373-1376`), so `-rpcbind=127.0.0.1 -rpcbind=0.0.0.0` drops `0.0.0.0`, while `-rpcbind=[::1] -rpcbind=0.0.0.0` listens on both (verified on v32.1 binary, checked 2026-12-15).
  - Early address-based allow check closes refused sockets without an HTTP reply (`src/httpserver.cpp:847-853`, checked 2026-11-29; Core v31.1 answered HTTP 403 at `httpserver.cpp:216-222`).
  - Cookie is written via temp file under umask `0077`, renamed over `-rpccookiefile`, then chmodded per `-rpccookieperms`; failure aborts RPC startup (`src/rpc/request.cpp:105-146`, `src/httprpc.cpp:255-268`, `src/init.cpp:739-740`, checked 2026-11-25).
  - `-rpcwhitelistdefault` defaults to 1 once any `-rpcwhitelist` is set, and at 1 a user without a whitelist (including `__cookie__`) may call nothing; at 0, users without a whitelist (`__cookie__`, `src/rpc/request.cpp:86`) keep all calls (`src/init.cpp:748`, `src/httprpc.cpp:107-120,300-322`, checked 2026-11-27). A `-rpcwhitelist` entry is `user:call,call`, split at the first colon, with calls separated by commas or spaces (`src/httprpc.cpp:315-322`, checked 2026-11-27). A colon in an `-rpcauth` user name fails start (`src/httprpc.cpp:300-310`, checked 2026-11-27). Refused calls return HTTP 403 (`src/bitcoin-cli.cpp:1259`).
  - `-rpcauth` is not network-only and is marked sensitive (`src/init.cpp:736`, checked 2026-12-12); it uses HMAC-SHA256 keyed by salt text (`src/httprpc.cpp:62-81`, `share/rpcauth/rpcauth.py:20-22`), returning HTTP 401 on mismatch (`src/httprpc.cpp:215-225`). `-includeconf` is forbidden on CLI (`src/common/args.cpp:244-249`), is read from config outside any section or in the chain's own section, and fails start if unreadable (`src/common/config.cpp:161-210`, checked 2026-12-12).
  - `-noconf` skips reading any config file (`src/common/config.cpp:142-149`); `bitcoin-cli` uses the cookie only while `-rpcpassword` is empty (`src/bitcoin-cli.cpp:1212-1217,1241-1242`, checked 2026-12-26).
  - `-rest` is off by default, serves unauthenticated `/rest/` on the RPC HTTP server behind `-rpcallowip`, and returns 404 when disabled (`src/init.cpp:172,734,788`, `src/rest.cpp:1194-1220`, `src/httpserver.cpp:197-199,848`, `doc/REST-interface.md:1-7`, checked 2026-11-27).
- Storage, P2P and runtime flags:
  - `-blocksdir` holds `<network>/blocks` and fails start if missing (`src/common/args.cpp:298-321`, `src/init.cpp:506,998-1000`); block index stays in `<dataDir>/blocks/index` (`src/init.cpp:1212`, checked 2026-11-26).
  - `-txindex` can be enabled on an existing data directory and builds in the background (`doc/release-notes/release-notes-0.17.0.md:347-351`, checked 2026-11-25).
  - `-dbcache`, `-prune`, `-bind` (default onion bind on `port + 1`), `-listen`, `-listenonion`, `-port`, `-proxy`, and `-natpmp` (default `true`, `src/mapport.h:8`): `src/init.cpp:524,541,567,576-577,599,612,627` (checked 2026-12-25). Under `-listen=0`, Core disables `-natpmp` and rejects `-bind` (`src/init.cpp:798-805,820-843,1046-1055`, checked 2026-12-25).
  - Upstream unit uses `Type=notify` via `-startupnotify` with `NotifyAccess=all` and `TimeoutStartSec=infinity` (`contrib/init/bitcoind.service:21-40`, checked 2026-11-24). Block loader sets `SCHED_BATCH` via `pthread_setschedparam` (`src/util/batchpriority.cpp:17-25`, `src/init.cpp:2104`, checked 2026-11-24).

### Mutinynet and BIPs

- Mutinynet parameters (`signetchallenge=512102f7…51ae`, `addnode=45.79.52.207:38333`, `dnsseed=0`, `signetblocktime=30`) agree across `chrisguida/nix-bitcoin` `cee2ce8` (`modules/bitcoind.nix:291-296`), `kuutamolabs/kld` `b63e68a87e1e` (`nix/modules/bitcoind.nix:50-53`), and `btcpayserver/NBXplorer` `35dd3164f50c` (`docker-compose.mutiny.yml:18-21`, checked 2026-11-24).
- BIP 123 (Soft Forks, `bitcoin/bips` `0d99ffd39fda`, `bip-0123.mediawiki:50`, checked 2026-11-24): "In a soft fork, some structures that were valid under the old rules are no longer valid under the new rules. Structures that were invalid under the old rules continue to be invalid under the new rules."
- BIP 325 (Genesis Block and Message Start, `bip-0325.mediawiki:87,96`, checked 2026-11-24): all signets share genesis `00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6`, and the challenge sets the message start.
- Inquisition deployments activate on block version signalling (`benthecarman/bitcoin` `2fda7bfc027e`, `src/kernel/chainparams.cpp:91-116`); mutinynet's 2023 branch set its covenant deployment `ALWAYS_ACTIVE` (`f036909dbe28`, checked 2026-11-24).

### nixpkgs (`d33083e7`)

- `withWallet = false` adds `-DENABLE_WALLET:BOOL=FALSE` to `cmakeFlags` (`pkgs/by-name/bi/bitcoin/package.nix:23,165-166`, checked 2026-12-28).
- `services.bitcoind.<name>` defaults to `/var/lib/bitcoind-<name>`, user `bitcoind-<name>`, `Restart=on-failure`, no `ExecStartPre`, writes `rpc.users` and `extraConfig` into store `bitcoin.conf` (`-conf`), and wires `port`, `dbCache`, `prune`, `-rpcport` and `extraCmdlineOptions` (`nixos/modules/services/networking/bitcoind.nix:24-35,75,81,122-154,217-258`, checked 2026-11-24 at `3457b69a` and 2026-12-25 at `d33083e7`).

### systemd and Linux

- Default start limit: `DefaultStartLimitBurst=5`, `DefaultStartLimitIntervalSec=10s` (`systemd-system.conf(5)`). `@resources` includes `sched_setscheduler` (`systemd-analyze syscall-filter @resources`). `systemd-notify` blocks until processed unless `--no-block` (`systemd-notify(1)`), so a short-lived `-startupnotify` child's notification is not lost before exit under `NotifyAccess=all`. Checked 2026-11-24 on systemd 260.
- `+` prefix runs outside unit sandboxing (`systemd.service(5)`), allowing `ip addr` to open netlink sockets blocked by `RestrictAddressFamilies` (verified in VM 2026-11-27, systemd 260).
- `PrivateDevices=true` + `ProtectSystem=strict` still allow writes to `/dev/shm` and `/dev/mqueue` without `ReadOnlyPaths`, and `PrivateIPC=` isolates System V IPC and message queues (spec 01 External evidence, systemd 260 and 262.2).
- Linux IPv6 socket rules: binding unscoped `fe80::1` fails with `EINVAL`; binding a `tentative` IPv6 address fails with `EADDRNOTAVAIL` (verified in VM 2026-12-25).

### bitcoinix (`85ad9aa4`, MIT)

- `ReadOnlyPaths` and `HOME=/var/empty` adapted from `bitcoinix/bitcoinix` `pkgs/lib.nix:27-32,235-238`; passing `-listenonion=0` with `-proxy` adapted from `modules/bitcoind.nix:701-704` (checked 2026-12-25).
