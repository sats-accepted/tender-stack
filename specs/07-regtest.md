# Spec 07: Regtest network

## Motivation

A client's end-to-end tests need a Lightning network to run against.
The ones this repository's services serve build their own in Docker:
bitcoind, an LSP and a payer as LDK Server nodes, and the client's other
servers, each configured by hand. Those copies drift from what the
modules run: different LSPS2 terms, splice depths, builds and flags.
`nixosModules.regtest` runs one regtest network from the modules
themselves, with the LSP on spec 05's schedule, under
`services.lsp.regtest`, so a client tests against what it will meet.
`packages.regtest-vm` runs it in a QEMU guest that a user starts on a
Linux host with Nix and KVM, without root.

It is for tests run one after another. A test suite that starts a
network per test, many at once, keeps its containers: a guest takes
seconds to boot, not the fraction of one a container takes.

Rejected:
- Named LDK Server instances in spec 05's module, so the payer would
  be a second module instance: every option path, rule and test of
  spec 05 would change for a node only this profile runs.
- The payer as the funding source, its on-chain wallet mined to: the
  clients fund through bitcoind's wallet (`createwallet`,
  `sendtoaddress`).

## Behaviour

- `services.lsp.regtest.enable` turns on, all on regtest:
  `services.lsp.bitcoind.regtest` with `wallet` and the host's
  `pkgs.bitcoind` (regardless of `services.lsp.useVersionLockedPkgs`);
  `services.lsp.esplora.regtest`; `services.lsp.ldk-server.regtest`
  with alias `regtest-lsp` and spec 05's schedule (opening fee 10000
  ppm, no minimum fee, payments of 1010102 to 250000000 msat,
  over-provisioning 1000000 ppm, the module's other defaults and its
  splice defaults); `services.lsp.rgs.regtest`, taking gossip from the
  LSP; `services.lsp.vss-server.regtest`; and the payer, `regtest-payer`,
  an LDK Server node from the LSP's package that serves no LSPS2 and
  announces no address. Runtime helpers (`socat`, `curl`, `jq`, and
  `coreutils`) always follow the host's `pkgs`; the other regtest
  services follow their own module defaults under
  `services.lsp.useVersionLockedPkgs`.
- Because `services.lsp.vss-server` is per-network, enabling the
  profile enables `services.lsp.vss-server.regtest` (default port
  `18080`, separate unit, user, socket, and `vss_regtest` database)
  without colliding with a host's other networks' VSS instances.
- The schedule is fixed, and `lsps2.enable` is on: a package without
  LSPS2 service fails evaluation (spec 05) instead of dropping it.
- The LSP's seed is BIP39's test vector for 32 zero bytes, and its node
  id 032713c3f0458d32aa5eeacb5b86e52e9ff64fc96bad34842598f2f909cd337071;
  the payer's is the vector for 32 0xff bytes, node id
  0223349fbb14f5ae13da1d42d919ef09da385101e2309643cc284757a23aaa5879.
  Each is written only where no seed exists yet.
- bitcoind runs with `-fallbackfee=0.0001`, so its wallet sends at
  10 sat/vB while the chain has no fee estimates.
- bitcoind's RPC takes user `harness` and user `payer`, both with
  password `regtest`. `harness` may call the chain, mining and wallet
  RPCs a test funds and mines with; `payer` the chain calls ldk-node
  makes.
- `firewall.interfaces` empty (the default), every service listens on
  loopback alone. Set, each listens on every IPv4 address, and those
  interfaces admit its port: bitcoind's RPC and REST 18443 (from
  `rpcAllowFrom` alone, which evaluation requires with it; REST takes
  no credentials, spec 02), Esplora 3002, VSS 18080, the LSP's P2P
  19735, RGS 18011, the payer's P2P 29735, and the LSP's and payer's
  admin APIs at 13537 and 23537.
- The admin APIs stay on loopback (spec 05); a forwarder unit per node
  carries 13537 to the LSP's `grpc.port` (default 13536) and 23537 to
  the payer's 23536. Each
  forwarder (`regtest-*-grpc`) allows `AF_INET` and `AF_INET6` only
  (dropping `AF_UNIX`), so it needs no local resolver masking. All
  units inherit `ReadOnlyPaths = [ "/run" "/dev" "/dev/mqueue" ]`
  (leaving each unit's declared `ReadWritePaths`, such as
  `exportDirectory` `/run/regtest` on `regtest-export`, writable) and
  `LimitCORE=0` from `nix/hardening.nix`, and `regtest-export`'s
  privileged `+` `ExecStartPre` (`mkdir`) runs with `HOME=/var/empty`.
  `regtest-export` stays unmasked because it is a regtest-only oneshot
  running as root with `CAP_DAC_OVERRIDE` that polls local services to
  write credentials and node info.
- `regtest-export` waits until bitcoind, Esplora, RGS's HTTP server and
  `vss-server-regtest` answer (polling each HTTP service's configured
  `bindAddress`, with wildcards `0.0.0.0` and `::` mapped to same-family
  loopback) and both nodes report their node info, first mining a block
  if bitcoind reports initial block download. Evaluation fails if
  `services.lsp.rgs.regtest.http.enable` is `false`, because
  `regtest-export` waits on `rgs-regtest-http.service`. It writes to
  `exportDirectory` (default `/run/regtest`) a directory per node, `lsp`
  and `payer`, each with `tls.crt`, `admin.macaroon`, `node-info.json`
  and `node-id`, and then `ready`, holding the time in seconds.

`packages.regtest-vm` (`regtest-vm`, and `just regtest-up` and
`regtest-down`):
- The guest has 2 GiB of memory, 2 cores and a 4 GiB qcow2 disk, reads
  the host's Nix store, and runs the profile open on its one interface
  to QEMU's user network, whose gateway is `rpcAllowFrom`. It overrides
  `services.lsp.vss-server.regtest.port` to `8080` to match
  `regtest-vm`'s host port forward (`8080 + offset`).
- `regtest-vm up` keeps its state in `--dir` (default
  `$XDG_STATE_HOME/lsp-regtest`). It starts on a new disk unless
  `--keep`, refuses to start while a guest from the same directory
  runs, and forwards each guest port at the host port listed by
  `regtest-vm ports` plus `--offset`. By default every forward binds
  127.0.0.1 alone. With `--client-bind IPV4`, the four client-facing
  forwards (`esplora`, `lsp_p2p`, `rgs`, `vss`) bind that IPv4 address
  while the five admin forwards (`bitcoind_rpc`, `lsp_grpc`,
  `payer_p2p`, `payer_grpc`, `ssh`) stay on 127.0.0.1; `--client-bind`
  refuses `0.0.0.0` so a wildcard listener cannot expose ports on
  unintended host interfaces. `up` fails before starting the guest if a
  host port lies outside 1024-32767 or something already listens on it.
- Each `up` makes a new SSH key pair in the directory and hands the
  public half to the guest through a shared directory; `regtest-vm
  ssh` runs a command as root with it. The export is shared the same
  way, to `<dir>/export`.
- `up` returns once `ready` appears. It fails, naming the console
  log, when the guest exits first, or after `--timeout` (default
  300 s), having stopped the guest. It then writes `<dir>/env`, which
  a client sources: exported variables holding every endpoint as the
  host reaches it (using `--client-bind` for the four client endpoints
  and 127.0.0.1 for the admin ones, with `REGTEST_RGS_URL` at
  `/snapshot/v2` without a trailing slash per spec 04), the RPC user
  and password, both node ids, and the paths of both certificates and
  macaroons.
- `up` empties only a directory it made itself, marked by
  `.regtest-vm`, and refuses one holding other files.
- `regtest-vm down` powers the guest off and kills it if it is still
  running 30 s later. A recorded pid counts as the guest only while it
  is a process whose command line names the directory's disk.

## Boundaries

- The profile owns the services' settings on regtest and the payer,
  and no state outside its own regtest instances.
  The host owns how a client reaches the interfaces; `regtest-vm`
  forwards from host loopback by default, or from the `--client-bind`
  address for the four client ports (the host firewall still controls
  LAN access).
- `regtest-vm` needs Nix and nothing run as root. With `/dev/kvm`
  readable and writable by the user it runs under KVM; without, QEMU
  emulates the guest, far slower (not measured).
- The client owns its own nodes, which reach the network over
  bitcoind's RPC as `harness` or `payer` and the LSP's P2P port, and
  its wallet in bitcoind, created with `createwallet`.
- The LSP takes its graph from its peers: `rgsServerUrl` is unset, as
  spec 05's default (maintainer, 2026-12-15). RGS here takes gossip
  from the LSP alone, and an LDK Server node given an RGS source relays
  none of its peers' gossip and answers no gossip query, passing on
  only its own channels' announcements (Evidence). Inferred, untested:
  fed back from RGS, the LSP would learn only its own channels, and RGS
  would never hear of channels the LSP is not party to, such as those
  between a client's own nodes.

## Failure modes

- `regtest-vm` started with a library path from its caller's
  environment would load those libraries into QEMU; it clears
  `LD_LIBRARY_PATH` first.
- A host port above 32767 lies in the range Linux gives outgoing
  connections by default, where one may hold it for a moment, so `up`
  refuses it rather than fail now and then.
- A kept disk created before per-network VSS holds
  `/var/lib/vss-postgresql`, which triggers the legacy orphan guard in
  `vss-regtest-postgresql` (spec 01) and stalls `regtest-export` until
  `regtest-vm up` hits its 300 s default timeout (before
  `regtest-export`'s 10-minute start timeout). Run `regtest-vm up`
  without `--keep` once for a fresh disk.
- A kept disk restarts bitcoind with the client's wallet unloaded
  (spec 02): the client calls `loadwallet`.
- The node certificates name `localhost` and 127.0.0.1 by default (plus
  any `grpc.tlsHosts` set on the LSP, spec 05), so a client calling an
  admin API by another address fails TLS verification; it calls through
  a forward to 127.0.0.1.
- RGS writes a snapshot at its start and then at each 3-hour step, so a
  channel announced after the start reaches clients only after a
  restart of `rgs-regtest` or the next step.
- Esplora serves nothing while bitcoind is in initial block download,
  which Core enters at each start and leaves only once its tip is under
  24 h old: a fresh chain, or a kept one left a day. `regtest-export`
  mines a block for it.
- A service that never answers holds `regtest-export`, and the boot
  with it, until the unit's 10-minute start timeout fails it; `ready`
  is then never written.
- A host where `ldk-server-regtest` ran before the profile keeps that
  node's random seed: the LSP's id differs from the one above, and RGS,
  which dials the fixed id, takes no gossip. Deleting
  `/var/lib/ldk-server-regtest` (the node's funds and channels with it)
  restores the fixed seed.
- A node started before bitcoind answers exits ("Failed to determine
  the current chain tip on first startup") and is restarted: the LSP
  30 s later (spec 05), the payer 5 s later.
- Inferred, untested: passing `--client-bind` an IPv4 address not
  assigned to any host interface passes validation and `ports`, then
  QEMU fails to bind at start and `up` exits pointing at `console.log`.

## Constraints

- The seeds and the RPC password are public: the seeds are BIP39's
  test vectors, and the password is in this spec. They control only
  this profile's regtest instances. The seeds are the keys of the
  regtest LSP and payer, which hold regtest coins alone. The password
  belongs to the `harness` and `payer` users of `bitcoind-regtest`, an
  instance apart from any other network's, with its own data
  directory, cookie and RPC port (spec 02). A mainnet or mutinynet
  instance on the same host shares none of them. The same values used
  anywhere else, a seed for a node on another network or the password
  for another RPC user, are anyone's to read.
- The export keeps each certificate's and macaroon's mode from the
  node (0600 and 0400), so only the export's owner reads them: root, or
  in `regtest-vm` the host's user that owns the shared directory. A
  macaroon grants the whole admin API (spec 05).
- With `--client-bind` set to a LAN address, any peer admitted by the
  host firewall reaches unauthenticated Esplora and RGS, a VSS where
  any key may store (spec 01), and an LSP whose seed is public. The
  five admin ports stay on 127.0.0.1.

## Evidence

- ldk-server reads its BIP39 mnemonic from `keys_mnemonic` in its
  storage directory and writes a random one only when the file is
  absent: ldk-server ba5c446 ldk-server/src/util/entropy.rs:20-48. Read
  2026-12-15. On the zero-entropy vector the LSP's node id is
  032713c3…7071: `tests/regtest.nix` reads it from the export, and RGS
  connects to it by that id.
- The admin API's self-signed certificate names `localhost` and
  127.0.0.1 plus any `[tls] hosts`: ba5c446
  ldk-server/src/util/tls.rs:119-120. Read 2026-12-15.
- The admin macaroon is at
  `<storage>/<network>/macaroons/admin.macaroon` and the certificate at
  `<storage>/tls.crt`: ba5c446 ldk-server/src/main.rs:110,148,
  ldk-server/src/macaroons/persistence.rs:26-28,
  ldk-server/src/util/tls.rs:65. Read 2026-12-15.
- Core's wallet falls back to no fee rate by default
  (`DEFAULT_FALLBACK_FEE = 0`, v32.1 src/wallet/wallet.h:106) and then
  refuses to send without an estimate: "Fee estimation failed.
  Fallbackfee is disabled." (src/wallet/spend.cpp:1174). Read
  2026-12-15.
- RGS's snapshot interval must be a positive multiple of 10800 s
  (`RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL`, default 10800): rgs
  5e9bf58 src/config.rs:46-53. Read 2026-12-15.
- Core sets initial block download at each start and clears it once
  the tip is within `-maxtipage`, default 24 h: v32.1
  src/validation.cpp:3291-3299, src/chain.h:431-437,
  src/kernel/chainstatemanager_opts.h:24. electrs a5e1bd6 waits while
  bitcoind reports it (src/daemon.rs:1266-1271) and logs "waiting for
  bitcoind sync to finish". Read 2026-12-15.
- The two seeds are the 24-word vectors for entropy 00…00 and ff…ff
  in the vectors BIP 39 links from its "Test vectors" section
  (trezor/python-mnemonic vectors.json). ldk-server parses the file as
  a BIP39 mnemonic and fails on one it cannot (ba5c446
  ldk-server/src/util/entropy.rs:26-32); both start, and
  `tests/regtest.nix` reads both node ids above from the export. Read
  2026-12-15.
- `tests/regtest-assertions.nix` evaluates the profile, closed and
  open, beside a host `services.lsp.vss-server.mainnet` bound to another
  address on another interface, and beside mainnet and mutinynet
  bitcoind: none of the profile's assertions fails, `vss-server.mainnet`
  keeps its bind and interfaces, `regtest-export` waits for
  `vss-server-regtest`, opening the profile opens port `18080`, and
  neither other network gains an RPC user, the fallback fee or the
  wallet.
- `tests/regtest.nix` runs the profile (which enables
  `vss-server-regtest` itself) and a second machine as the client: it
  checks `vss-server-regtest` answers `/metrics` and rejects unsigned
  `/vss/getObject` with `401`, reads the export, funds through a
  bitcoind wallet as `harness`, has the payer open an announced channel
  to the LSP, buys a JIT channel from a client node of its own through
  the LSP, paid by the payer, and finds the channel in an RGS snapshot
  after a restart.
- `checks.regtest-vm-ports`, 2026-12-25: exercises `regtest-vm ports`
  with `--offset` and `--client-bind`, verifies rejection of out-of-range
  ports, malformed offsets/timeouts, non-IPv4 `--client-bind` values and
  `0.0.0.0`, and runs `nix/regtest/launcher.sh` `up` against a stub VM
  to verify `QEMU_NET_OPTS` and `<dir>/env` (four client ports on
  `--client-bind`, five admin ports on `127.0.0.1`, `REGTEST_RGS_URL`
  ending in `/snapshot/v2`).
- Measured 2026-12-25 on a 32-core x86_64 host:
  `regtest-vm up --offset 1000 --client-bind 127.0.0.2` booted to
  `ready` in 16 s; `ss -Hltn` showed `esplora` (4002), `vss` (9080),
  `rgs` (19011) and `lsp_p2p` (20735) bound to `127.0.0.2` and all five
  admin ports bound to `127.0.0.1`, with Esplora (`/blocks/tip/height`
  = 1), VSS (`/metrics` = 200) and RGS's HTTP server answering on
  `127.0.0.2`, and `regtest-vm down` shutting the guest down over
  `127.0.0.1:19022`. Cross-host LAN reachability was not tested.
- QEMU's user network takes forwards from `QEMU_NET_OPTS` at start, so
  the guest carries none of its own: nixpkgs 3457b69
  nixos/modules/virtualisation/qemu-vm.nix:1352-1371. Read 2026-12-15.
- `ip_local_port_range`, the ports Linux gives outgoing TCP and UDP,
  defaults to 32768-60999 (torvalds/linux
  Documentation/networking/ip-sysctl.rst, read 2026-12-15 on master),
  and read so on the measured host. There a forward to 33002 failed to
  bind once while nothing listened on it; that an outgoing connection
  held it is inferred.
- Measured 2026-12-15 on a 32-core x86_64 host, every package already
  built: `up` to `ready` 16-17 s on a new disk and 11-12 s with
  `--keep`, 18 s for a second copy beside the first; QEMU's resident
  memory 706-748 MiB per guest; the disk 84 MiB new and 120 MiB after a
  wallet and a funded LSP. After `down` and `up --keep`, the chain and
  the LSP's balance were kept and the client's wallet loaded again with
  `loadwallet`.
- The admin macaroon is written mode 0400 (ba5c446
  ldk-server/src/macaroons/persistence.rs:115); the certificate with
  `fs::write` (ldk-server/src/util/tls.rs:141), so under the unit's
  `UMask=0077` (nix/hardening.nix) it is 0600. Read 2026-12-15.
- QEMU falls back to emulation where KVM is missing: nixpkgs 3457b69
  nixos/lib/qemu-common.nix:39 asks for `accel=kvm:tcg`. Read
  2026-12-15.

- With an RGS source, ldk-node gives the peer handler an
  `IgnoringMessageHandler` for routing messages instead of its P2P
  gossip sync: ldk-node 681da29 src/builder.rs:2389-2410,2450-2470.
  That handler answers every announcement `Ok(false)`, every channel
  update `Ok(None)`, and range queries with nothing (rust-lightning
  d94367cb lightning/src/ln/peer_handler.rs:172-213). The peer handler
  forwards a peer's announcement only on `true` and its update only on
  `Some` (:2737-2768), and broadcasts the node's own channel
  announcements whatever the handler answers (:3371-3383). Read
  2026-12-15.
- `checks/flake-assertions.nix`, 2026-12-25: asserts `regtest-lsp-grpc`
  and `regtest-payer-grpc` set `RestrictAddressFamilies = [ "AF_INET"
  "AF_INET6" ]` with no `InaccessiblePaths`, and `ldk-server-regtest`,
  `regtest-payer` and `regtest-export` carry no `InaccessiblePaths`.
- `tests/regtest-assertions.nix`, 2026-12-25: pins that setting
  `services.lsp.rgs.regtest.http.enable = false` fails evaluation.

## Open questions

- None.
