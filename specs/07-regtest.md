# Spec 07: Regtest network

## Motivation

A client's end-to-end tests need a Lightning network to run against.
The clients that this repository's services serve build their own in
Docker: bitcoind, an LSP and a payer as LDK Server nodes, and the
client's other servers, each configured by hand. Those copies drift from
what the modules run, with different LSPS2 terms, splice depths, builds,
and flags. `nixosModules.regtest` runs one regtest network from the
modules themselves, with the LSP on spec 05's schedule, under
`services.lsp.regtest`. A client then tests against what it will meet.
`packages.regtest-vm` runs that network in a QEMU guest that a user
starts on a Linux host with Nix and KVM, without root.

The profile is for tests that run one after another. A test suite that
starts a network per test, many at once, should keep its containers. A
guest takes seconds to boot, while a container takes a fraction of a
second.

Rejected:
- Named LDK Server instances in spec 05's module, so that the payer
  would be a second module instance. Every option path, rule, and test
  of spec 05 would change for a node that only this profile runs.
- The payer as the funding source, with blocks mined to its on-chain
  wallet. The clients fund through bitcoind's wallet (`createwallet`,
  `sendtoaddress`).

## Behaviour

- `services.lsp.regtest.enable` turns on the following, all on regtest:
  - `services.lsp.bitcoind.regtest` with `wallet` and the host's
    `pkgs.bitcoind` (whatever `services.lsp.useVersionLockedPkgs` says).
  - `services.lsp.esplora.regtest`.
  - `services.lsp.ldk-server.regtest` with alias `regtest-lsp` and spec
    05's schedule: opening fee 10000 ppm, no minimum fee, payments of
    1010102 to 250000000 msat, over-provisioning 1000000 ppm, the
    module's other defaults, and its splice defaults.
  - `services.lsp.rgs.regtest`, taking gossip from the LSP.
  - `services.lsp.vss-server.regtest`.
  - The payer, `regtest-payer`, an LDK Server node from the LSP's package
    that serves no LSPS2 and announces no address.

  Runtime helpers (`socat`, `curl`, `jq`, and `coreutils`) always follow
  the host's `pkgs`. The other regtest services follow their own module
  defaults under `services.lsp.useVersionLockedPkgs`.
- `services.lsp.vss-server` is per-network, so enabling the profile
  enables `services.lsp.vss-server.regtest` (default port `18080`, with a
  separate unit, user, socket, and `vss_regtest` database). It does not
  collide with the VSS instances of a host's other networks.
- The schedule is fixed, and `lsps2.enable` is on. A package without
  LSPS2 service fails evaluation (spec 05) instead of dropping it.
- The LSP's seed is BIP39's test vector for 32 zero bytes, and its node
  id is 032713c3f0458d32aa5eeacb5b86e52e9ff64fc96bad34842598f2f909cd337071.
  The payer's seed is the vector for 32 0xff bytes, with node id
  0223349fbb14f5ae13da1d42d919ef09da385101e2309643cc284757a23aaa5879.
  Each seed is written only where no seed exists yet.
- bitcoind runs with `-fallbackfee=0.0001`, so its wallet sends at
  10 sat/vB while the chain has no fee estimates.
- bitcoind's RPC accepts user `harness` and user `payer`, both with
  password `regtest`. `harness` may call the chain, mining, and wallet
  RPCs that a test funds and mines with. `payer` may call the chain RPCs
  that ldk-node makes.
- With `firewall.interfaces` empty (the default), every service listens
  on loopback alone. When it is set, each service listens on every IPv4
  address, and those interfaces admit its port:
  - bitcoind's RPC and REST: 18443, from `rpcAllowFrom` alone, which
    evaluation requires with it. REST takes no credentials (spec 02).
  - Esplora: 3002.
  - VSS: 18080.
  - The LSP's P2P: 19735.
  - RGS: 18011.
  - The payer's P2P: 29735.
  - The LSP's and payer's admin APIs: 13537 and 23537.
- The admin APIs stay on loopback (spec 05). A forwarder unit per node
  carries 13537 to the LSP's `grpc.port` (default 13536) and 23537 to
  the payer's 23536. Each forwarder (`regtest-*-grpc`) allows `AF_INET`
  and `AF_INET6` only (dropping `AF_UNIX`), so it needs no local
  resolver masking.
- All units inherit `ReadOnlyPaths = [ "/run" "/dev" "/dev/mqueue" ]`
  and `LimitCORE=0` from `nix/hardening.nix`. Each unit's declared
  `ReadWritePaths` stay writable, such as `exportDirectory`
  `/run/regtest` on `regtest-export`. `regtest-export`'s privileged `+`
  `ExecStartPre` (`mkdir`) runs with `HOME=/var/empty`. `regtest-export`
  stays unmasked because it is a regtest-only oneshot. It runs as root
  with `CAP_DAC_OVERRIDE` and polls local services to write credentials
  and node info.
- `regtest-export` waits until bitcoind, Esplora, RGS's HTTP server, and
  `vss-server-regtest` answer and both nodes report their node info. It
  first mines a block if bitcoind reports initial block download. It
  polls each HTTP service's configured `bindAddress`, and maps the
  wildcards `0.0.0.0` and `::` to same-family loopback. Evaluation fails
  if `services.lsp.rgs.regtest.http.enable` is `false`, because
  `regtest-export` waits on `rgs-regtest-http.service`. It writes to
  `exportDirectory` (default `/run/regtest`) a directory per node, `lsp`
  and `payer`, each with `tls.crt`, `admin.macaroon`, `node-info.json`,
  and `node-id`. It then writes `ready`, which holds the time in seconds.

`packages.regtest-vm` provides `regtest-vm`, and `just regtest-up` and
`regtest-down`:
- The guest has 2 GiB of memory, 2 cores, and a 4 GiB qcow2 disk. It
  reads the host's Nix store and runs the profile open on its one
  interface to QEMU's user network, whose gateway is `rpcAllowFrom`. It
  overrides `services.lsp.vss-server.regtest.port` to `8080` to match
  `regtest-vm`'s host port forward (`8080 + offset`).
- `regtest-vm up` keeps its state in `--dir` (default
  `$XDG_STATE_HOME/lsp-regtest`). It starts on a new disk unless you
  pass `--keep`. With `--keep`, the chain and the LSP's balance survive
  `down` and `up`. It refuses to start while a guest from the same
  directory runs. It forwards each guest port at the host port that
  `regtest-vm ports` lists, plus `--offset`.
  - By default every forward binds 127.0.0.1 alone.
  - With `--client-bind IPV4`, the four client-facing forwards
    (`esplora`, `lsp_p2p`, `rgs`, `vss`) bind that IPv4 address, while
    the five admin forwards (`bitcoind_rpc`, `lsp_grpc`, `payer_p2p`,
    `payer_grpc`, `ssh`) stay on 127.0.0.1.
  - `--client-bind` refuses `0.0.0.0`, so a wildcard listener cannot
    expose ports on unintended host interfaces.

  `up` fails before it starts the guest if a host port lies outside
  1024-32767 or something already listens on it.
- Each `up` makes a new SSH key pair in the directory and hands the
  public half to the guest through a shared directory. `regtest-vm ssh`
  runs a command as root with that key pair. The guest shares the export
  the same way, to `<dir>/export`.
- `up` returns once `ready` appears. It fails, naming the console log,
  when the guest exits first. It also fails after `--timeout` (default
  300 s), and stops the guest. On success it writes `<dir>/env`, which a
  client sources. The file holds these exported variables:
  - every endpoint as the host reaches it (using `--client-bind` for the
    four client endpoints and 127.0.0.1 for the admin ones, with
    `REGTEST_RGS_URL` at `/snapshot/v2` without a trailing slash per
    spec 04),
  - the RPC user and password,
  - both node ids,
  - the paths of both certificates and macaroons.
- `up` empties only a directory that it made itself, marked by
  `.regtest-vm`, and refuses one that holds other files.
- `regtest-vm down` powers the guest off and kills it if it is still
  running 30 s later. A recorded pid counts as the guest only while it
  belongs to a process whose command line names the directory's disk.

## Failure modes

- A caller's environment can hold a library path that would load those
  libraries into QEMU. `regtest-vm` clears `LD_LIBRARY_PATH` first.
- A host port above 32767 lies in the range that Linux gives outgoing
  connections by default, where a connection may hold it for a moment.
  `up` refuses such a port instead of failing now and then.
- A kept disk created before per-network VSS holds
  `/var/lib/vss-postgresql`. That directory triggers the legacy orphan
  guard in `vss-regtest-postgresql` (spec 01) and stalls
  `regtest-export` until `regtest-vm up` hits its 300 s default timeout
  (before `regtest-export`'s 10-minute start timeout). Run
  `regtest-vm up` without `--keep` once for a fresh disk.
- A kept disk restarts bitcoind with the client's wallet unloaded
  (spec 02). The client calls `loadwallet`.
- The node certificates name `localhost` and 127.0.0.1 by default, plus
  any `grpc.tlsHosts` set on the LSP (spec 05). A client that calls an
  admin API by another address fails TLS verification. It must call
  through a forward to 127.0.0.1.
- RGS writes a snapshot at its start and then at each 3-hour step. A
  channel announced after the start reaches clients only after a restart
  of `rgs-regtest` or at the next step.
- Esplora serves nothing while bitcoind is in initial block download.
  Core enters that state at each start and leaves it only once its tip
  is under 24 h old. This affects a fresh chain, or a kept one left for
  a day. `regtest-export` mines a block to end it.
- A service that never answers holds `regtest-export`, and the boot with
  it, until the unit's 10-minute start timeout fails it. `ready` is then
  never written.
- A host where `ldk-server-regtest` ran before the profile keeps that
  node's random seed. The LSP's id then differs from the one above, and
  RGS, which dials the fixed id, takes no gossip. Deleting
  `/var/lib/ldk-server-regtest` restores the fixed seed, and deletes the
  node's funds and channels with it.
- A node that starts before bitcoind answers exits ("Failed to determine
  the current chain tip on first startup") and is restarted: the LSP
  30 s later (spec 05), the payer 5 s later.
- Inferred, untested: if you pass `--client-bind` an IPv4 address that
  no host interface has, it passes validation and `ports`. QEMU then
  fails to bind at start, and `up` exits pointing at `console.log`.
- Untested: cross-host LAN reachability with `--client-bind` (only a
  loopback alias `127.0.0.2` has been measured), `--keep` persistence
  across `down` and `up` (manual only, no automated test), and QEMU
  software emulation performance when `/dev/kvm` is unavailable.

## Boundaries & constraints

- The profile owns the services' settings on regtest and the payer. It
  owns no state outside its own regtest instances.
  The host owns how a client reaches the interfaces. `regtest-vm`
  forwards from host loopback by default, or from the `--client-bind`
  address for the four client ports. The host firewall still controls
  LAN access.
- `regtest-vm` needs Nix and runs nothing as root. If the user can read
  and write `/dev/kvm`, it runs under KVM. Otherwise QEMU emulates the
  guest, which is far slower.
- Enabling the regtest profile adds no RPC user, fallback fee, or wallet
  to mainnet or mutinynet `bitcoind`.
- The client owns its own nodes, which reach the network over
  bitcoind's RPC as `harness` or `payer` and over the LSP's P2P port.
  The client also owns its wallet in bitcoind, created with
  `createwallet`.
- The LSP takes its graph from its peers: `rgsServerUrl` is unset, as
  in spec 05's default. RGS here takes gossip from the LSP alone. An LDK
  Server node with an RGS source relays none of its peers' gossip and
  answers no gossip query; it passes on only its own channels'
  announcements (External evidence). Inferred, untested: if the LSP were
  fed from RGS, it would learn only its own channels, and RGS would
  never hear of channels that the LSP is not party to, such as those
  between a client's own nodes.
- The seeds and the RPC password are public. The seeds are BIP39's test
  vectors, and the password is in this spec. They control only this
  profile's regtest instances. The seeds are the keys of the regtest LSP
  and payer, which hold regtest coins alone. The password belongs to the
  `harness` and `payer` users of `bitcoind-regtest`. That instance is
  separate from any other network's, with its own data directory,
  cookie, and RPC port (spec 02). A mainnet or mutinynet instance on the
  same host shares none of them. If you use the same values anywhere
  else, such as a seed for a node on another network or the password for
  another RPC user, anyone can read them.
- The export keeps each certificate's and macaroon's mode from the node
  (0600 and 0400), so only the export's owner reads them. The owner is
  root, or in `regtest-vm` the host user that owns the shared directory.
  A macaroon grants the whole admin API (spec 05).
- With `--client-bind` set to a LAN address, any peer that the host
  firewall admits reaches unauthenticated Esplora and RGS, a VSS where
  any key may store (spec 01), and an LSP whose seed is public. The five
  admin ports stay on 127.0.0.1.

## External evidence

### ldk-server

Checked 2026-12-15 at `ldk-server` `ba5c446`:
- Reads its BIP39 mnemonic from `keys_mnemonic` in its storage
  directory, writes a random one only when absent, and fails on an
  unparseable file (`ldk-server/src/util/entropy.rs:20-48`).
- Admin API self-signed certificate names `localhost` and `127.0.0.1`
  plus any `[tls] hosts` (`ldk-server/src/util/tls.rs:119-120`).
- Admin macaroon is at `<storage>/<network>/macaroons/admin.macaroon`
  with mode `0400` (`ldk-server/src/main.rs:110, 148`,
  `ldk-server/src/macaroons/persistence.rs:26-28, 115`). The certificate
  is at `<storage>/tls.crt`, written with `fs::write`
  (`ldk-server/src/util/tls.rs:65, 141`), so under `UMask=0077` it is
  `0600`.

### BIP 39

Checked 2026-12-15:
- The two seeds are the 24-word vectors for entropy `00…00` and `ff…ff`
  in the vectors linked from BIP 39's "Test vectors" section
  (`trezor/python-mnemonic` `vectors.json`).

### Bitcoin Core

Checked 2026-12-15 at Bitcoin Core `v32.1`:
- Wallet fallback fee defaults to 0 (`DEFAULT_FALLBACK_FEE = 0`,
  `src/wallet/wallet.h:106`) and refuses to send without an estimate
  (`"Fee estimation failed. Fallbackfee is disabled."`,
  `src/wallet/spend.cpp:1174`).
- Sets initial block download at each start and clears it once the tip
  is within `-maxtipage`, default 24 h (`src/validation.cpp:3291-3299`,
  `src/chain.h:431-437`, `src/kernel/chainstatemanager_opts.h:24`).

### Blockstream/electrs

Checked 2026-12-15 at `a5e1bd6`:
- Waits while bitcoind reports IBD (`src/daemon.rs:1266-1271`), logging
  `"waiting for bitcoind sync to finish"`.

### rapid-gossip-sync-server

Checked 2026-12-15 at `5e9bf58`:
- `RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL` must be a positive
  multiple of 10800 s (default 10800, `src/config.rs:46-53`).

### ldk-node and rust-lightning

Checked 2026-12-15 at `ldk-node` `681da29` and `rust-lightning`
`d94367cb`:
- With an RGS source, ldk-node gives the peer handler an
  `IgnoringMessageHandler` for routing messages instead of P2P gossip
  sync (`ldk-node` `src/builder.rs:2389-2410, 2450-2470`). That handler
  answers announcements `Ok(false)`, updates `Ok(None)`, and range
  queries with nothing (`rust-lightning`
  `lightning/src/ln/peer_handler.rs:172-213`). The peer handler relays
  peer gossip only on `true`/`Some` (`:2737-2768`), while still
  broadcasting its own channel announcements (`:3371-3383`).

### nixpkgs QEMU VM

Checked 2026-12-15 at nixpkgs `3457b69`:
- QEMU's user network takes port forwards from `QEMU_NET_OPTS` at start
  (`nixos/modules/virtualisation/qemu-vm.nix:1352-1371`).
- Falls back to software emulation where KVM is missing via `accel=kvm:tcg`
  (`nixos/lib/qemu-common.nix:39`).

### Linux

Checked 2026-12-15 at `torvalds/linux` master:
- `ip_local_port_range` defaults to `32768-60999`
  (`Documentation/networking/ip-sysctl.rst`).
