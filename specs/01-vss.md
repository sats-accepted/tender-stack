# Spec 01: VSS

## Motivation

The first caller is a Lightning node on ldk-node that keeps its durable
state in VSS through `Builder::build_with_vss_store`, which speaks
vss-server's signature auth; it passes a fixed store id and no extra
headers. `nixosModules.vss-server` runs lightningdevkit/vss-server for
it on a host the node reaches over the LAN.

Rejected:
- The host's `services.postgresql`: one instance per host, so VSS would
  share its version, upgrades and roles with whatever else the host runs.
- JWT auth: it verifies tokens but issues none, so it needs an issuer
  nobody runs yet.
- DynamicUser for either unit: initdb could not resolve its own uid on
  first boot, and PostgreSQL's peer auth resolves vss-server's uid to a
  name the same way (the second inferred). See the module's commit
  message, `git log --grep DynamicUser`.

## Behaviour

- vss-server listens on `bindAddress:port`, loopback by default. The API
  is under `/vss`; `/metrics` answers without auth.
- `/vss/getObject`, `/vss/putObjects`, `/vss/deleteObject` and
  `/vss/listKeyVersions` need a signature-auth header; any other path but
  `/metrics` answers 400. The binary is built with the `sigs` feature
  alone, so no JWT key can switch the scheme.
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`. Naming an interface while `bindAddress` is on
  loopback fails evaluation, and so does a `bindAddress` beyond loopback
  while `networking.firewall.enable` is off, even on a host that runs
  firewalld alone.
- PostgreSQL runs as `vss-postgresql.service`: no TCP listener, a private
  network namespace, `pg_hba` with peer auth on the socket and TCP
  rejected. vss-server connects through `/run/vss-postgresql` as role
  `vss`, which owns database `vss`; each start creates both if missing.
  Its dynamic shared memory is System V, set on the command line, so a
  cluster whose `postgresql.conf` says otherwise still starts.
- A cluster lives in `/var/lib/vss-postgresql/<major>`. While that
  directory holds no cluster and another directory there does, PostgreSQL
  refuses to start.
- Neither the host's `/dev/shm` nor its `/dev/mqueue` is writable inside
  either unit, and its System V IPC and message queues live in a private
  IPC namespace.
- Logs go to the journal alone, at `logLevel` (default `info`). A failed
  get, put or list appears only from `debug`, a failed delete only from
  `trace`.

## Boundaries

The module owns vss-server, its PostgreSQL instance and the firewall rule
for its port. It does not own:
- admission: signature auth isolates storage by key but lets any key
  create storage, so the interfaces named are the gatekeeper and the host
  decides what reaches them;
- TLS, rate limiting and authentication beyond signatures;
- backups of `/var/lib/vss-postgresql`;
- upgrading a cluster to a new PostgreSQL major version.

It checks `networking.firewall.enable`, not that a firewall started or
what else the host opens in it: a port allowed on every interface, or a
trusted interface, admits vss-server's port too. It assumes the client
encrypts values and obfuscates keys, as ldk-node does, since the server
stores what it is sent.

## Failure modes

- PostgreSQL exits or crashes: it restarts (an explicit `systemctl stop`
  leaves it down), and vss-server keeps running and reconnects on its
  next request. Requests in between fail, and the client sees the error.
- PostgreSQL cannot start (a permanent fault, the version guard): after
  five starts in a window of five full start-and-stop cycles the unit is
  failed and shows in `systemctl --failed`. vss-server gives up after
  five starts in a minute.
- The cluster is lost: every node's state in it is lost, and a node that
  restores from VSS sees an empty store. On mutinynet that costs test
  coins; on mainnet it would cost channel state.

## Constraints

- Plain HTTP on a LAN: fit for mutinynet only. The server sees
  ciphertext, its sizes, timing, the store id, the client's public key
  and obfuscated keys, so which keys change and how often.
- The signature-auth header signs a constant, the public key and a
  timestamp, not the request, and passes for 24 hours either side of
  now. Over plain HTTP, anyone who sees one request can replay its header
  for a day: read the store's ciphertext, list its keys, overwrite or
  delete its objects. Encryption stops them forging readable state, not
  destroying it. TLS closes this to the network but not to whoever
  terminates it.
- At `debug`, vss-server, through tokio-postgres, logs each statement
  with its parameters, so the journal holds a second copy of the store.

## Evidence

Read 2026-11-23 unless stated; vss-server at 406370659b56.
- ldk-node's `build_with_vss_store` takes fixed headers and builds the
  store with signature auth: ldk-node 349779e (amackillop/ldk-node)
  src/builder.rs:860-866.
- vss-server verifies JWTs but "operators must provide their own token
  issuance service": README.md:104.
- Signature auth "**must** be paired with a network-level gatekeeper":
  README.md:109.
- The signature covers `SIGNING_CONSTANT`, the public key and the time
  string, and the time must be within 24 hours of now:
  auth-impls/src/signature.rs:58-84.
- Paths `/vss`, `/metrics`, the four API paths and the 400 for any other:
  server/src/vss_service.rs:68,82,93-139.
- Default features `jwt`, `sigs`, `postgres-native-tls`: server/Cargo.toml:13.
- DSN `postgresql://user:password@address/db`, password mandatory:
  server/src/util/config.rs:199,214. tokio-postgres 0.7.16 reads a
  percent-encoded socket directory as the URL host: src/config.rs:198.
- Console logs on stdout and stderr besides the file:
  server/src/util/logger.rs:93-115. One level for every crate: :63,83-84.
- Request failures at `debug` for get, put and list, at `trace` for
  delete: server/src/vss_service.rs:152,168,197,183.
- Statement parameters at `debug`: tokio-postgres 0.7.16
  src/query.rs:20-30,45.
- vss-server reconnects a dead connection before a query:
  impls/src/postgres_store.rs:122. `tests/vss-server-lan.nix` kills
  PostgreSQL, sees a request fail with 500 while it is down, then reads
  the value back once systemd has restarted it, under the same
  vss-server PID.
- ldk-node derives a data encryption key and a key obfuscator from the
  seed: ldk-node 349779e (amackillop/ldk-node) src/io/vss_store.rs:106-108.
- nixpkgs' PostgreSQL unit restarts always under a start limit
  (nixos/modules/services/databases/postgresql.nix:802,866-867) and names
  data directories by `psqlSchema`
  (pkgs/servers/sql/postgresql/generic.nix:557), nixpkgs 3457b69a.
- NixOS's firewall rules, `networking.firewall.interfaces` among them,
  apply only under `networking.firewall.enable`, on each backend:
  nixos/modules/services/networking/firewall-iptables.nix:322,
  firewall-nftables.nix:62, firewall-firewalld.nix:7. The firewalld
  daemon runs under `services.firewalld.enable` alone
  (firewalld/default.nix:42,57). The firewalld backend refuses
  `networking.firewall.interfaces` (firewall-firewalld.nix:8-15). Read
  2026-11-24, nixpkgs 3457b69a.
- Inferred from those: a firewalld host with
  `networking.firewall.enable` on can bind vss-server beyond loopback
  but cannot name interfaces; with it off, `firewall.interfaces` would
  reach no backend.
- Under `PrivateDevices=true` with `ProtectSystem=strict`, a unit still
  writes the host's world-writable `/dev/shm` and `/dev/mqueue`: a VM
  unit under `nix/hardening.nix` without its `ReadOnlyPaths` created
  files there that the host listed while the unit ran, 2026-11-25,
  systemd 260 (nixpkgs 3457b69a). `RemoveIPC` deletes them only once the
  unit stops. bitcoinix/bitcoinix da2a8ae2 pkgs/lib.nix makes `/dev`
  read-only for the same reason.
- `PrivateIPC=` gives a unit "its own set of System V IPC identifiers
  and its own POSIX message queue file system": systemd.exec(5), systemd
  260.
- With `/dev/shm` read-only, PostgreSQL 18 set to
  `dynamic_shared_memory_type = posix` stops at start with "could not
  open shared memory segment ... Read-only file system", and initdb
  picks `sysv` itself: VM runs, 2026-11-25. A cluster initialized while
  `/dev/shm` was writable may hold `posix`. `tests/vss-server.nix` writes
  `posix` into `postgresql.conf` and sees the server start with `sysv`.
- Under DynamicUser, initdb failed on first boot ("could not look up
  effective user ID ... user does not exist"): the module's first VM test
  run, 2026-11-22, recorded in its commit message; no test reproduces it.

## Open questions

- Backups of `/var/lib/vss-postgresql` before the store holds anything
  worth more than test coins.
- A patch scoping `logLevel` to vss-server's own crates, if the journal's
  size at `debug` becomes a problem.
