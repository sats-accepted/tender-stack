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

- `services.lsp.bitcoind.<network>.package` is the build each network
  runs. By default it is:
  - `packages.bitcoind`, stock Core, for mainnet, testnet4, signet and
    regtest
  - `packages.bitcoind-mutinynet`, Core with `-signetblocktime`, for
    mutinynet

  When `services.lsp.useVersionLockedPkgs` is `false`, both defaults build
  from the host's `pkgs`. Mutinynet's Core 32.1 assertion is evaluated
  lazily, only when mutinynet's package is forced. Runtime helpers
  (`openssl` and `iproute2`) always come from the host's `pkgs`.
- While mutinynet is enabled, its package must declare
  `passthru.lsp.signetBlockTime`. Evaluation fails, naming the option, for
  a package that does not, because Core without the patch refuses the flag
  and every start would fail. A package without `passthru.lsp` declares no
  capability. Mainnet, testnet4, signet and regtest take any build.
- `services.lsp.bitcoind.mainnet.enable` runs `bitcoind-mainnet` with
  Core's mainnet defaults: DNS seeds, and its data at the top of the data
  directory.
- `services.lsp.bitcoind.mutinynet.enable` runs `bitcoind-mutinynet` on
  mutinynet's signet. It sets mutinynet's challenge, a 30 s block time,
  its seed peer as `-addnode`, and no DNS seeds.
- `services.lsp.bitcoind.testnet4.enable` runs `bitcoind-testnet4` with
  `-testnet4`, on Bitcoin Core's public testnet4 network.
- `services.lsp.bitcoind.signet.enable` runs `bitcoind-signet` with
  `-signet`, on Bitcoin Core's default signet network.
- `services.lsp.bitcoind.regtest.enable` runs `bitcoind-regtest` with
  `-regtest`. This is a private chain with no peers that starts at its
  genesis block, and the client mines it through RPC.
- By default bitcoind accepts no inbound peers (`-listen=0`) and makes
  outbound connections only.
- Setting `p2p.listen = true` opts into inbound P2P on `p2p.port`. It
  passes `-listen=1 -listenonion=0 -natpmp=0`, which explicitly disables
  Core's default PCP/NAT-PMP router port mapping.
- The default `p2p.port` is:
  - 8333 for mainnet
  - 18444 for regtest
  - 38333 for mutinynet
  - 48333 for testnet4
  - 58333 for signet

  Core's default signet P2P port is 38333, which mutinynet holds here, so
  signet uses 58333 and both can run side by side.
- `p2p.bind` defaults to empty, which lets Core bind every interface and
  its default `127.0.0.1:(p2p.port + 1)` onion port, even with
  `-listenonion=0`. An explicit `p2p.bind` skips that extra loopback
  listener.
  - The module passes each address as `-bind`, with IPv6 bracketed.
  - It deduplicates and collapses the addresses per address family.
    `0.0.0.0` or `::` replaces the other entries in its family, without
    adding loopback automatically.
  - It waits up to 60 s for the explicit non-loopback addresses, matched
    per family, along with those of `rpc.bind`. The wait clears IPv6 DAD.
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
- RPC listens on loopback, 127.0.0.1 and ::1, which is Core's default, at
  `rpc.port`. That is the network's RPC port:
  - 8332 for mainnet
  - 38332 for mutinynet
  - 48332 for testnet4
  - 58332 for signet
  - 18443 for regtest

  Core's own default signet RPC port is 38332, which mutinynet holds here,
  so signet uses 58332 and both can run side by side. Because `rpc.port`
  is read-only, a local signet client passes `-rpcport=58332`.
- `rpc.bind` (default none) adds addresses that RPC and REST listen on.
  They are IPv4 or non-link-local IPv6 addresses, excluding IPv4-mapped
  IPv6 `::ffff:0:0/96` and unscoped link-local `fe80::/10`.
- `rpc.allowFrom` adds the IPv4 or IPv6 addresses or CIDR subnets that RPC
  and REST accept besides loopback. It excludes `::ffff:0:0/96` and still
  allows `fe80::/10`. Evaluation requires both `rpc.bind` and
  `rpc.allowFrom`, or neither.
- Loopback (`127.0.0.1` and `[::1]`) stays bound, deduplicated per address
  family. The start waits up to 60 s for each explicit non-loopback
  address to appear without `tentative` or `dadfailed` flags
  (`ip -o addr show to "$address" -tentative -dadfailed`), then fails.
- Wildcards are handled per address family because Core sets `IPV6_V6ONLY`
  on IPv6 listeners:
  - `0.0.0.0` binds every IPv4 address. It replaces `127.0.0.1` and other
    IPv4 entries, and no IPv4 address is awaited.
  - `::` binds every IPv6 address. It replaces `[::1]` and other IPv6
    entries, and no IPv6 address is awaited.

  A wildcard in one family never suppresses the wait for explicit
  non-loopback addresses in the other family.
- Clients authenticate with the cookie at `rpc.cookieFile`,
  `/run/bitcoind-<network>/cookie`, which bitcoind writes anew at each
  start. Its directory is mode 0750, owned by the unit's user and by
  `rpc.group`, `bitcoind-<network>-rpc`, so only that group's members
  reach the cookie. The file itself is readable by all
  (`-rpccookieperms=all`). A local client joins `rpc.group`. `rpc.port`,
  `rpc.cookieFile` and `rpc.group` are read-only, for clients to read.
- Each enabled network installs `bitcoin-cli-<network>`. It is the
  package's `bitcoin-cli` with `-noconf`, `-rpcconnect=127.0.0.1`, the
  network's `-rpcport`, `-rpccookiefile` and chain flag, so no
  `bitcoin.conf` is read. The chain flag is `-regtest`, `-testnet4`,
  `-signet` (for signet and mutinynet), or none for mainnet.
- When root runs `bitcoin-cli-<network>`, it clears the environment except
  `HOME=/var/empty` and runs as the unit's user. When any other user runs
  it, it runs as that caller, who needs `rpc.group` to read the cookie.
  The caller's arguments follow the pinned ones, so a caller can still
  override them.
- `rpc.users.<name>` (default none) adds an RPC user with a password, who
  may make its `calls` and no others. Any other call gets HTTP 403. The
  cookie's user keeps every call. A name takes only letters, digits, `_`
  and `-`, and it is not `__cookie__`. Evaluation enforces this.
- A user's password is given as exactly one of `passwordHMAC` or
  `passwordFile`, and evaluation requires exactly one. `passwordHMAC` is
  Core's rpcauth `<salt>$<hmac>`. `passwordFile` is a file outside the Nix
  store that root reads, ignoring its trailing newlines.
- For `passwordFile` users, each start first runs a step as root. The step
  writes each user's `rpcauth` line, under a fresh random salt, to
  `rpcauth.conf` beside the cookie, mode 0600 and owned by the unit's
  user. bitcoind's conf file includes it. A user whose file is missing,
  unreadable or empty gets no line, and the step logs which user and why.
  bitcoind starts and answers that user with HTTP 401.
- `txindex` (default off) keeps an index of every transaction.
- `rest.enable` (default off) serves Core's REST interface on the RPC port
  and its binds. It gives read-only chain and mempool data under `/rest/`.
- `blocksDir` (default unset) moves the block and undo files to
  `<blocksDir>/<chain subdirectory>/blocks`, which is `<blocksDir>/blocks`
  on mainnet. The chain state, block index and indexes stay in the data
  directory. The unit requires the mount that holds `blocksDir`.
- There is no wallet by default. A package that declares
  `passthru.lsp.noWallet` is taken to be built without one. While `wallet`
  is off (the default), the unit passes `-disablewallet` for every other
  package. Core then loads no wallet, including one named by `-wallet`,
  and answers every wallet RPC with "Method not found".
- Both default packages declare `passthru.lsp.noWallet`. The declaration
  is true only while some entry of their `cmakeFlags` names
  `ENABLE_WALLET` and each such entry is exactly
  `-DENABLE_WALLET:BOOL=FALSE`. A rebuild with the wallet through
  `override` or `overrideAttrs` therefore gets the flag.
- Turning `wallet` on leaves out `-disablewallet`. A package built with
  the wallet then serves its RPC to the cookie's clients and to any RPC
  user whose `calls` name them. While the network is enabled, evaluation
  fails if the package declares `passthru.lsp.noWallet`, since that build
  has no wallet. The message names, as the fix, the network's default
  package rebuilt with the wallet.
- The unit is `Type=notify`. It is active once bitcoind has loaded its
  chain state, not when the process starts. It has no start timeout and
  has ten minutes to stop.
- Inside the unit, `/run` and `/dev` are read-only. Under `/run`, the
  unit's declared `ReadWritePaths`, namely the cookie directory, are the
  exception. `/dev` includes `/dev/shm`, `/dev/mqueue` and
  `/dev/hugepages`. Core dumps are off (`LimitCORE=0`), and System V IPC
  and message queues live in a private IPC namespace. The privileged `+`
  `ExecStartPre` commands (`awaitBinds` and `writeAuth`) export
  `HOME=/var/empty`. Local resolver socket directories are not masked,
  because bitcoind performs DNS and peer resolution.
- The unit's exposure under `systemd-analyze security` stays at or below
  1.4.

## Boundaries

The module owns the bitcoind unit, its flags and its hardening. It does
not own:
- The disks. The data directory lives where nixpkgs puts it,
  `/var/lib/bitcoind-<network>`, and the host creates, owns and mounts
  `blocksDir`.
- Any client. A client joins `rpc.group` or sets `txindex` or
  `rest.enable` itself. An RPC user or a bind beyond loopback arrives with
  the client that needs it.
- A user's `passwordFile`. The host or the client creates it, and the
  module only reads it.
- The firewall for RPC. The module opens no RPC port. A host that sets
  `rpc.bind` admits its clients in its own firewall, and Core closes the
  connection of any source outside `rpc.allowFrom` without an HTTP reply.
  For inbound P2P, the module opens `p2p.port` only on
  `p2p.firewall.interfaces` when `p2p.listen` is on. It also checks
  `networking.firewall.enable` while `p2p.firewall.managed` is on.

nixpkgs' `services.bitcoind.<network>` belongs to the module. A host that
sets it directly, rather than through `services.lsp.bitcoind`, is outside
this spec.

The module assumes that the host reaches the internet, since its peers are
there, and that mutinynet's seed peer answers on first start.

## Failure modes

- bitcoind exits with an error. nixpkgs' `Restart=on-failure` starts it
  again after 30 s. That keeps it under systemd's default start limit
  (five starts in ten seconds), so it retries until the fault clears.
- bitcoind hangs while loading its chain state, for instance on a failing
  disk. With no start timeout, the unit stays activating and never fails,
  and clients ordered after it never start. The operator sees it in
  `systemctl status`, not in `systemctl --failed`.
- The seed peer is down on first start. With DNS seeds off and an empty
  address book, the node finds no peers and stays at height 0 until the
  seed returns. Once synced, it keeps the addresses that peers gave it.
- The cookie's directory is missing, or bitcoind cannot write it. bitcoind
  fails to start, and it retries as above. `/run` empties at each boot, and
  systemd-tmpfiles recreates the directory at boot and at each activation.
- `blocksDir` is missing. systemd cannot set up the unit's mount namespace
  and fails the start (status 226/NAMESPACE) before bitcoind runs, so no
  block files land anywhere else. It retries as above.
- An `rpc.bind` or `p2p.bind` address is not assigned, because the
  interface that holds it is not up yet. The start fails after 60 s and
  retries as above, and each attempt waits 60 s again. An unassigned
  `p2p.bind` address blocks the whole unit, including RPC clients. If an
  IPv6 address is present on an interface but stuck in `tentative` or
  `dadfailed` after 60 s, the wait fails with
  `"$address is still tentative or dadfailed after 60 s; not starting without it"`
  instead of
  `"no interface has $address after 60 s; not starting without it"`.
  Clients ordered after the unit wait with it. Without the wait, Core would
  start bound to loopback alone, and the clients beyond it would find
  nothing.
- A user's `passwordFile` is missing, unreadable or empty. bitcoind starts
  without that user, so its other clients keep their chain. It refuses the
  user with HTTP 401 until a bitcoind start after the file appears, and
  nothing restarts bitcoind when the file appears. A client's own restart
  does not help, since bitcoind reads the file only at its own start. A
  file that a secret step creates after bitcoind starts is therefore not
  read until bitcoind restarts. The deployment orders the file's creation
  before `bitcoind-<network>`.
- The data directory is lost. The node syncs the chain again from its
  peers. With `wallet` off, no state is unique to the data directory. With
  `wallet` on, it holds the wallet's keys, which are found nowhere else.
  Whatever they control is lost with it unless the deployment backs up the
  wallet, which the module does not do.
- With `wallet` on, bitcoind restarts with only the wallets that its
  settings name loaded. A wallet that a client made with `createwallet`
  stays unloaded after a restart unless it was created with
  `load_on_startup`. The client loads it with `loadwallet`.
- Unsetting `prune` after blocks have been pruned does not restore deleted
  blocks. Core requires a reindex with re-download. The `esplora` and `rgs`
  assertions check `prune == null` at evaluation time only, so they pass in
  that state.

## Constraints

- A network joins as an entry with its default package, the capabilities
  its package must declare, its flags, RPC port and default P2P port.
- The node validates mutinynet's blocks without Inquisition's soft forks.
  It accepts every block an Inquisition node accepts but enforces fewer
  rules, and it does not relay transactions that use their opcodes.
- Every member of `rpc.group` can call every RPC, including `stop`, because
  no whitelist covers the cookie's user. A client that should have less
  gets an entry in `rpc.users` instead.
- A user's `passwordHMAC` lands in the world-readable Nix store, in the
  bitcoin.conf that nixpkgs writes. The salted HMAC guards the password
  only as well as the password resists guessing, so the password must be
  long and random. A `passwordFile` user's HMAC stays in `/run`, out of the
  store.
- REST takes no credentials, so with `rest.enable`, every local user reads
  it, whether or not the user is in `rpc.group`. Only the RPC binds and
  allowed addresses limit who reaches it.
- `-signetblocktime` takes any positive value, but a value above the
  two-week retarget timespan makes the retarget interval zero, and Core
  then takes a height modulo zero. The module fixes the value at 30.
- Mutinynet's data directory, including txindex, takes about 14 GiB, of
  which 10.9 GiB is block and undo files.
- RPC ports 38332 (mutinynet), 48332 (testnet4) and 58332 (signet) fall
  inside Linux's default ephemeral port range (32768-60999,
  `net.ipv4.ip_local_port_range`). Because `rpc.port` is read-only, hosts
  that run those networks reserve them in
  `net.ipv4.ip_local_reserved_ports` rather than override the port.
- Default P2P ports 38333 (mutinynet), 48333 (testnet4) and 58333 (signet),
  and their default onion ports (`p2p.port + 1`, when `p2p.bind` is empty),
  fall inside Linux's default ephemeral port range (32768-60999). Hosts
  either reserve them in `net.ipv4.ip_local_reserved_ports` or override
  `p2p.port`.

## Evidence

Read 2026-11-24, except the cookie and txindex lines, read 2026-11-25.
- Mutinynet's parameters, `signetchallenge=512102f7…51ae`,
  `addnode=45.79.52.207:38333`, `dnsseed=0` and `signetblocktime=30`, agree
  across chrisguida/nix-bitcoin cee2ce8 modules/bitcoind.nix:291-296,
  kuutamolabs/kld b63e68a87e1e nix/modules/bitcoind.nix:50-53 and
  btcpayserver/NBXplorer 35dd3164f50c docker-compose.mutiny.yml:18-21.
- `-signetblocktime` sets `consensus.nPowTargetSpacing` for a custom signet
  (benthecarman/bitcoin 2fda7bfc027e, ported to v32.1 as amackillop/bitcoin
  98946bed9e20, src/chainparams.cpp, src/kernel/chainparams.cpp).
- The retarget interval is `nPowTargetTimespan / nPowTargetSpacing`, and
  retargeting takes the height modulo it (Bitcoin Core v32.1
  src/consensus/params.h:130, src/pow.cpp:20).
- "In a soft fork, some structures that were valid under the old rules are
  no longer valid under the new rules. Structures that were invalid under
  the old rules continue to be invalid under the new rules" (BIP 123, Soft
  Forks, bitcoin/bips 0d99ffd39fda, bip-0123.mediawiki:50).
- Core's relay policy discourages upgradable NOPs and OP_SUCCESS (v32.1
  src/policy/policy.h:121,130).
- Inquisition's deployments activate only on a block version that signals
  them (benthecarman/bitcoin 2fda7bfc027e src/kernel/chainparams.cpp:91-116).
  Mutinynet's 2023 branch set its covenant deployment `ALWAYS_ACTIVE`
  (benthecarman/bitcoin f036909dbe28 "Activate cov tools").
- Every signet shares the genesis block
  00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6, and the
  challenge sets the message start (BIP 325, Genesis Block and Message
  Start, bip-0325.mediawiki:87,96). `tests/bitcoind.nix` reads that hash and
  mutinynet's challenge from `getblockchaininfo`.
- RPC binds "127.0.0.1 and ::1 i.e., localhost" by default (v32.1
  src/init.cpp:737).
- An unknown command-line parameter fails Core's argument parsing with
  "Invalid parameter %s" (v32.1 src/common/args.cpp:230-236), and fails
  bitcoind's start with "Error parsing command line arguments: %s"
  (src/bitcoind.cpp:120-122). So stock Core given `-signetblocktime` fails
  to start. Read 2026-12-13. The `bitcoind-mutinynet` check runs
  `packages.bitcoind` with the flag and pins that failure.
  `tests/bitcoind-assertions.nix` pins the assertion with nixpkgs'
  `bitcoind` and with a stand-in package without `passthru.lsp`, and it
  pins that a set package reaches the unit's `ExecStart`.
- `-disablewallet` is a wallet option, "Do not load the wallet and disable
  wallet RPC calls" (v32.1 src/wallet/init.cpp:53). Under it, the node logs
  each `-wallet` it ignores (src/wallet/init.cpp:85-93) and constructs no
  wallet loader (src/wallet/init.cpp:103-112). The wallet loader is the
  client through which init registers the wallet RPCs, verifies wallet
  files and loads wallets (src/init.cpp:1592-1594,1640-1644,2004-2008,
  src/wallet/interfaces.cpp:545-558). A call with no registered method gets
  "Method not found", error -32601 (src/rpc/server.cpp:876,
  src/rpc/protocol.h:57). A build without the wallet compiles
  src/dummywallet.cpp instead (src/CMakeLists.txt:283-284), which accepts
  `-disablewallet` among its hidden arguments (src/dummywallet.cpp:27-53,
  src/common/args.cpp:686-691). nixpkgs' `withWallet = false` adds
  `-DENABLE_WALLET:BOOL=FALSE` to the build's `cmakeFlags`
  (pkgs/applications/blockchains/bitcoin/default.nix:25,160-161, nixpkgs
  3457b69a). Read 2026-12-13.
- The `bitcoind-disablewallet` check starts nixpkgs' `bitcoind` with
  `-disablewallet -wallet=<a wallet it created>` and gets error -32601 from
  `listwallets`, with both log lines, and it starts `packages.bitcoind` with
  the flag. `tests/bitcoind-assertions.nix` pins that:
  - the default packages' units carry no `-disablewallet`
  - a package without the declaration, or a default rebuilt with the
    wallet, gets the flag unless `wallet` is on
  - `wallet` on fails with a default package and passes with nixpkgs'
    `bitcoind` or a default rebuilt with the wallet
- Core loads at startup the wallets in its `wallet` setting, which
  `createwallet` and `loadwallet` add to only when called with
  `load_on_startup` true (v32.1 src/wallet/load.cpp:81,123,
  src/wallet/rpc/wallet.cpp:367). Read 2026-12-15. `tests/bitcoind.nix` runs
  regtest on nixpkgs' `bitcoind` and has its `createwallet` answered "Method
  not found". Switched to `wallet` on, the same build creates a wallet,
  mines to its address and reports the matured coinbase as its balance.
- Mainnet's genesis block is
  000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f (v32.1
  src/kernel/chainparams.cpp:160), its RPC port is 8332 and its data
  directory subdirectory is empty (src/chainparamsbase.cpp:44), read
  2026-11-26. `tests/bitcoind.nix` reads that hash from
  `getblockchaininfo`.
- Regtest's genesis block is
  0f9188f13cb7b2c71f2a335e3a4fc328bf5beb436012afca590b1a11466e2206 (v32.1
  src/kernel/chainparams.cpp:633), its RPC port is 18443 and its data
  directory subdirectory is `regtest` (src/chainparamsbase.cpp:52).
  `generatetodescriptor` takes a descriptor without a checksum, so a node
  without a wallet mines to `raw(51)` (src/rpc/mining.cpp:215-218). Read
  2026-11-27. `tests/bitcoind.nix` reads that hash, mines a block and sees
  height 1.
- systemd's default start limit is five starts in ten seconds
  (`DefaultStartLimitBurst=5`, `DefaultStartLimitIntervalSec=10s`,
  systemd-system.conf(5), systemd 260).
- Core's own unit is `Type=notify` through `-startupnotify` with
  `NotifyAccess=all` and `TimeoutStartSec=infinity` (v32.1
  contrib/init/bitcoind.service:21-40).
- bitcoind sets its block loader to `SCHED_BATCH` with
  `pthread_setschedparam` (v32.1 src/util/batchpriority.cpp:17-25,
  src/init.cpp:2104). systemd's `@resources` set holds `sched_setscheduler`
  (`systemd-analyze syscall-filter @resources`, systemd 260).
- `systemd-notify` waits until the service manager has processed its
  message, unless `--no-block` is given, so a child's notification is not
  lost under `NotifyAccess=all` (systemd-notify(1), systemd 260).
- bitcoind writes the cookie to a temporary file under its umask (0077),
  renames it over `-rpccookiefile`, then sets the permissions that
  `-rpccookieperms` names, and a failure at any step stops the RPC server
  from starting (v32.1 src/rpc/request.cpp:105-146,
  src/httprpc.cpp:255-268). The options are at src/init.cpp:739-740.
- With no `-rpcwhitelist`, RPC users are unrestricted
  (`-rpcwhitelistdefault`, v32.1 src/init.cpp:748). Once any `-rpcwhitelist`
  is set, `-rpcwhitelistdefault` defaults to 1 and a user without a
  whitelist may call nothing. At 0, that user keeps every call
  (src/httprpc.cpp:107-120,314). A whitelist lists calls separated by commas
  or spaces after the first colon (src/httprpc.cpp:315-322), and an
  `-rpcauth` whose name holds a colon fails the start
  (src/httprpc.cpp:300-310). The cookie's user is `__cookie__`
  (src/rpc/request.cpp:86). bitcoin-cli reports a refused call as "server
  returned HTTP error 403" (src/bitcoin-cli.cpp:1259). Read 2026-11-27.
  `tests/bitcoind.nix` makes the user's call, has its `stop` refused, then
  stops the node with the cookie.
- nixpkgs writes each `rpc.users` entry as an `rpcauth=` line of a
  bitcoin.conf in the store, passed with `-conf`
  (nixos/modules/services/networking/bitcoind.nix:24-35,217-226,239,
  nixpkgs 3457b69a).
- Core refuses `-includeconf` on the command line (v32.1
  src/common/args.cpp:244-249) and reads it from the conf file, outside any
  section or in the chain's own, failing the start when an included file
  cannot be read (src/common/config.cpp:161-210). `-rpcauth` is not
  network-only and is marked sensitive (src/init.cpp:736). Core checks a
  password as HMAC-SHA256 keyed by the salt's text, compared with the hex
  HMAC (src/httprpc.cpp:62-81), as share/rpcauth/rpcauth.py:20-22 makes it,
  and answers a request whose credentials match no user with HTTP 401
  (src/httprpc.cpp:215-225). Read 2026-12-12. nixpkgs appends `extraConfig`
  to the bitcoin.conf it passes with `-conf`, and its `serviceConfig` sets
  no `ExecStartPre`
  (nixos/modules/services/networking/bitcoind.nix:217-258, nixpkgs
  3457b69a).
- `tests/bitcoind.nix` reads a password file that ends in a newline, makes
  the user's call and has its `stop` refused, and finds the HMAC file 0600
  without the password. With the file missing, and then empty, bitcoind
  starts, the journal names the skipped user and the reason, the user's
  password and an empty one both get 401, and the cookie still works. The
  file's return alone still gets 401, and a restart after it admits the
  user.
- `-blocksdir` holds the `blocks` directory of `.dat` files under the
  network's subdirectory, and Core refuses to start when it is missing
  (v32.1 src/common/args.cpp:298-321, src/init.cpp:506,998-1000). The block
  index stays at `<data directory>/blocks/index` (src/init.cpp:1212). Read
  2026-11-26. `tests/bitcoind.nix` checks both locations and the
  missing-directory failure on a second disk.
- `-rest` is off by default and registers its handlers under `/rest/` on the
  RPC's HTTP server, so it shares the RPC port, binds and `-rpcallowip`
  check, which runs before any handler (v32.1 src/init.cpp:172,734,788,
  src/rest.cpp:1194-1220, src/httpserver.cpp:848). Its document is titled
  "Unauthenticated REST Interface" (doc/REST-interface.md:1-7). Read
  2026-11-27. With no handler, a path under `/rest/` gets 404
  (src/httpserver.cpp:197-199). `tests/bitcoind.nix` reads
  `/rest/chaininfo.json` as `nobody`.
- Core always admits 127.0.0.0/8 and ::1 and adds each `-rpcallowip` (v32.1
  src/httpserver.cpp:96-108). It ignores `-rpcbind` unless `-rpcallowip` is
  set too, and then binds only the `-rpcbind` addresses
  (src/httpserver.cpp:213-237, src/init.cpp:735,737). It starts if any one
  bind succeeds (src/httpserver.cpp:1363-1386). Read 2026-11-27.
  `tests/bitcoind-lan.nix` reaches RPC and REST at the bound address from an
  allowed host, is refused from another, and fails the start while the
  address is gone.
- Core sets `IPV6_V6ONLY` on an IPv6 listener (v32.1
  src/httpserver.cpp:750), so ::1 and 0.0.0.0 bind side by side. A bind that
  finds the port taken fails with "Unable to bind to %s on this computer. %s
  is probably already running." (:771-776), which Core logs as a warning and
  passes over (:1373-1376). So 0.0.0.0 after 127.0.0.1 left Core on loopback
  alone. In a run on 2026-12-15 on the v32.1 binary,
  `-rpcbind=127.0.0.1 -rpcbind=[::1] -rpcbind=0.0.0.0` listened on 127.0.0.1
  and ::1 only and logged that warning, while
  `-rpcbind=[::1] -rpcbind=0.0.0.0` listened on 0.0.0.0 and ::1 and answered
  on 127.0.0.1. `tests/bitcoind-lan.nix` binds 0.0.0.0 on a second server
  and reaches it over the LAN and loopback.
- `checks/address-tests.nix` and `tests/bitcoind-assertions.nix`
  (2026-12-25) pin IPv4/IPv6 parsing, IPv4-mapped rejection, per-family
  wildcard and loopback deduplication, and mixed wildcard and explicit await
  behavior.
- `tests/ipv6-listeners.nix` (2026-12-25) verifies:
  - `rpc.bind = [ "::1" ]`
  - `rpc.bind = [ "::" ]`, binding `127.0.0.1:18443` and `[::]:18443` with
    `IPV6_V6ONLY`
  - that binding unscoped `("fe80::1", 0)` fails with `EINVAL`
  - that binding a `tentative` IPv6 address fails with `EADDRNOTAVAIL`
  - waiting for a `tentative` IPv6 address on a `veth` pair to clear DAD
    before starting `bitcoind-regtest`
  - that a duplicate address marked `dadfailed` (through the `veth` peer in
    a separate network namespace) fails `bitcoind-regtest` after 60 s with
    `"fd00:dead:beef::1 is still tentative or dadfailed after 60 s; not starting without it"`
- Core 32.1 checks a source against the allow list when it accepts the
  connection and, if the source is refused, destroys the socket without a
  reply ("Early address-based allow check", v32.1
  src/httpserver.cpp:847-853). 31.1 checked it per request and answered 403
  (v31.1 src/httpserver.cpp:216-222). Read 2026-11-29. curl reports no reply
  as exit 52 or a reset as 56, and an HTTP error under `-f` as 22 (curl(1)
  EXIT CODES, curl 8.23.0). Which of 52 and 56 a client sees depends on
  whether its request reached the socket before the close (inferred, with 56
  seen in the test). `tests/bitcoind-lan.nix` asserts 52 or 56 and no HTTP
  status for RPC and REST from the refused host.
- A command prefixed with `+` runs with full privileges, outside the unit's
  sandboxing (systemd.service(5), systemd 260). Under the unit's
  `RestrictAddressFamilies`, `ip addr` fails with "Cannot open netlink
  socket: Address family not supported by protocol", and with `+` it lists
  the addresses (a throwaway VM test, 2026-11-27).
- `-txindex` can be turned on for an existing data directory, and the index
  builds in the background (bitcoin/bitcoin
  doc/release-notes/release-notes-0.17.0.md:347-351, in the v32.1 tarball).
- nixpkgs' instance defaults to `/var/lib/bitcoind-<name>` and user
  `bitcoind-<name>`, passes `-rpcport` and `extraCmdlineOptions` on the
  command line, and restarts on failure
  (nixos/modules/services/networking/bitcoind.nix:75,81,246-249, nixpkgs
  3457b69a).
- A unit under `PrivateDevices=true` and `ProtectSystem=strict` still writes
  the host's `/dev/shm` and `/dev/mqueue` unless they are listed in
  `ReadOnlyPaths`, and `PrivateIPC=` covers System V IPC and message queues
  (spec 01's Evidence, 2026-11-25). `tests/bitcoind.nix` verifies
  `LimitCORE == 0` and `"Read-only file system"` on `/run`, `/dev/shm`,
  `/dev/mqueue` and `/dev/hugepages` (when present) inside each instance's
  mount namespace (2026-12-25). `ReadOnlyPaths` and `HOME=/var/empty` are
  adapted from `bitcoinix/bitcoinix` `85ad9aa4`
  `pkgs/lib.nix:27-32,235-238` (MIT).
- Measured on a host's first mutinynet sync: `getblockchaininfo` reported
  `size_on_disk` 11,722,524,429 bytes (block and undo files) at height
  3,622,486 on 2026-11-26, and `du -sh` of the data directory, including
  txindex and chain state, was 14G on 2026-11-29.
- Checked 2026-12-25, in Bitcoin Core v32.1:
  - `src/chainparamsbase.cpp:21` and `:23` declare `-testnet4` and
    `-signet`.
  - `:47-50` set `ChainType::TESTNET4` (`testnet4`, default RPC port
    `48332`) and `ChainType::SIGNET` (`signet`, default RPC port `38332`,
    which mutinynet holds here, so signet deviates to `58332`).
  - `src/common/args.cpp:936-942` handles network flag selection.

  `tests/bitcoind-assertions.nix` pins `testnet4`/`signet` RPC ports
  (`48332`/`58332`), `-testnet4`/`-signet` flags, default no-wallet builds,
  and stock package acceptance. `checks/flake-assertions.nix` enables all
  supported networks across every module simultaneously and verifies
  `-testnet4`, `-signet`, `-rpcport=48332`, `-rpcport=58332`, unique state
  directories (including `services.bitcoind.<n>.dataDir`) and users, and
  zero TCP port collisions.
- Checked 2026-12-25, in Bitcoin Core v32.1:
  - `src/kernel/chainparams.cpp:153,385,535,624` set default P2P ports
    `8333` (mainnet), `48333` (testnet4), `38333` (signet), and `18444`
    (regtest).
  - `src/init.cpp:524,541,567,576-577,599,612,627` declare `-dbcache`,
    `-prune`, `-bind` (default onion bind on port + 1), `-listen`,
    `-listenonion`, `-port`, `-proxy`, and `-natpmp` (default 1,
    `src/mapport.h:8` `DEFAULT_NATPMP = true`, also verified in `bitcoind`
    32.1 `-help`).
  - `:798-805`, `:820-843`, and `:1046-1055` govern parameter interactions,
    including disabling `-natpmp` under `-listen=0` and rejecting `-bind`
    with `-listen=0`.
  - nixpkgs' `nixos/modules/services/networking/bitcoind.nix:122-154,243-246`
    wires `port`, `dbCache`, and `prune` to `-port`, `-dbcache`, and
    `-prune`.
  - Passing `-listenonion=0` with `-proxy` is adapted from
    `bitcoinix/bitcoinix` `85ad9aa4` (`modules/bitcoind.nix:701-704`, MIT).

  `checks/flake-assertions.nix` enables `p2p.listen = true` on all five
  networks and verifies 46 unique TCP ports including P2P and default onion
  (`p2p.port + 1`). `tests/bitcoind-assertions.nix` pins all `p2p`, `prune`,
  `dbCache`, and `proxy` rules, proxy-only `-listenonion=0`, `-natpmp=0`,
  `p2p.bind` per-family wildcard collapsing and deduplication, and
  `allAwaited` filtering and dedupe against `rpc.bind`.
  `tests/bitcoind-lan.nix` verifies `p2p.listen = true` with `dbCache`,
  `prune`, TCP reachability on `p2p.port`, and waiting on `p2p.bind`.
- Checked 2026-12-26, in Bitcoin Core v32.1: `-noconf` leaves the config
  path empty and no file is read (`src/common/config.cpp:142-149`).
  `bitcoin-cli` uses the cookie only while `-rpcpassword` is empty, which a
  `bitcoin.conf` could set (`src/bitcoin-cli.cpp:1212-1217`), and with an
  unreadable cookie it reports "Failed to read cookie file and no
  rpcpassword was specified" (`:1241-1242`). `tests/bitcoind.nix` verifies:
  - `bitcoin-cli-<network>` on mainnet, mutinynet and regtest for root and
    for an `rpc.group` member whose `bitcoin.conf` sets
    `rpcconnect=127.0.0.2` and `rpcpassword=bogus`
  - that the plain `bitcoin-cli` follows that file
  - that a user outside the group fails
  - that root cannot read a root-only cookie copy through the wrapper
  - that root's call with `-conf=bitcoin.conf` looks in the unit user's
    home, not the caller's `HOME`

  A `bitcoin.conf`'s `rpcconnect` alone would lose to the pinned
  `-rpcconnect`.

## Open questions

- None.
