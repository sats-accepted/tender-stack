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
- Nightly `pg_dump` for backups: up to a day of writes lost, and a store
  restored to any earlier point can make a client broadcast a revoked
  commitment (Failure modes).
- Archiving with PostgreSQL's own `archive_command` and `pg_basebackup`:
  the durable copy, idempotent re-push, history files, retention and
  verification become this repository's shell and tests; pgBackRest
  already does each.
- nixpkgs' `services.pgbackrest`: one global config, tied to
  `services.postgresql`.
- Unencrypted or default-on off-site shipping: off-site storage stays
  opt-in (`backup.type = "s3"`), requires TLS with verification always
  enabled, and requires client-side AES-256-CBC encryption so the
  storage provider never holds plaintext.

## Behaviour

- Options live under `services.lsp.vss-server.<network>` for the fixed
  set of networks, each with its own default HTTP port: `mainnet`
  (`8080`), `regtest` (`18080`), `mutinynet` (`38080`), `testnet4`
  (`48080`), and `signet` (`58080`). Default ports in `32768-60999`
  fall inside Linux's default `ip_local_port_range` (spec 07); hosts
  using them should reserve them in `net.ipv4.ip_local_reserved_ports`
  or override `port`.
- The removed top-level `services.vss-server` option fails evaluation
  via `mkRemovedOptionModule` and points to
  `services.lsp.vss-server.<network>` and this spec's migration steps.
- `vss-server-<network>` listens on `bindAddress:port`, loopback by
  default. The API is under `/vss`; `/metrics` answers without auth.
- `maxRequestBodySize` (`types.nullOr (types.ints.between 1 1073741824)`,
  default `null`) sets `VSS_MAX_REQUEST_BODY_SIZE` when non-null. Null
  leaves the variable unset, using upstream's 1 GiB ceiling. Requests
  whose body exceeds the limit return HTTP `413` after auth (Evidence).
- `/vss/getObject`, `/vss/putObjects`, `/vss/deleteObject` and
  `/vss/listKeyVersions` need a signature-auth header; any other path but
  `/metrics` answers 400.
- `package` (default `packages.vss-server`, or built from the host's
  `pkgs` when `services.lsp.useVersionLockedPkgs` is `false`) is the
  build the unit runs, as its `bin/vss-server`. Runtime helpers
  (`postgresql_18`, `pgbackrest`, `coreutils`, `util-linux`, and `jq`)
  always follow the host's `pkgs`. It must declare
  `passthru.lsp.signatureAuth`:
  evaluation fails, naming `package`, for one that does not. The
  declaration says the build has `sigs`. A build without it exits at
  start, unless it is built with `--cfg noop_authorizer`: then, with no
  JWT key, it serves every request without auth, every client's store
  commingled under its store id (Evidence). Signature auth is a module
  guarantee as far as the declaration is true. The default declares it, built with the `sigs`
  feature alone, so no JWT key can switch its scheme.
- A build with `jwt` too switches to JWT when `VSS_JWT_RSA_PEM` reaches
  it. For each enabled network, evaluation fails, naming the route, if
  `systemd.services.vss-server-<network>.environment`,
  `systemd.globalEnvironment` (a null in the unit's masks the global),
  `systemd.settings.Manager.DefaultEnvironment`, or the unit's
  `Environment=` or `PassEnvironment=` mentions it, or the unit has an
  `EnvironmentFile=`, whose contents evaluation cannot see. Disabled
  networks are not inspected. The module passes vss-server no config
  file, the key's other source. A key set at runtime in the manager's
  environment (`systemctl set-environment`) is beyond evaluation.
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`. `bindAddress` accepts IPv4 or non-link-local
  IPv6 addresses (excluding IPv4-mapped IPv6 `::ffff:0:0/96` and
  unscoped link-local `fe80::/10`, spec 02 Evidence), validated by
  `nix/address.nix`. Naming an interface while `bindAddress` is on
  loopback fails evaluation. While `firewall.managed` is on (default
  `true`), a `bindAddress` beyond loopback while
  `networking.firewall.enable` is off fails evaluation, even on a host
  that runs firewalld alone; setting `firewall.managed = false` opts
  out for external firewalls and forbids `firewall.interfaces`.
- PostgreSQL runs as `vss-<network>-postgresql.service`: no TCP
  listener, a private network namespace, `pg_hba` with peer auth on the
  socket and TCP rejected. `vss-server-<network>` (user/group
  `vss-<network>`) connects through `/run/vss-<network>-postgresql` as
  role `vss-<network>`, which owns database `vss_<network>` (underscore,
  because upstream runs unquoted `CREATE DATABASE {db_name};`); each
  start creates both if missing. Its dynamic shared memory is System V,
  set on the command line, so a cluster whose `postgresql.conf` says
  otherwise still starts.
- A cluster lives in `/var/lib/vss-<network>-postgresql/<major>`. While
  that directory holds no cluster and another directory there does,
  PostgreSQL refuses to start.
- Legacy singleton orphan guard: before `makeRepo` and `initdb`, a
  privileged `+` `ExecStartPre` with `HOME=/var/empty` checks whether
  `/var/lib/vss-<network>-postgresql/<major>/PG_VERSION` is absent and
  any `/var/lib/vss-postgresql/*/PG_VERSION` exists. If so, PostgreSQL
  exits 1 naming `/var/lib/vss-postgresql` and `specs/01-vss.md`,
  without chowning any backup directory or initializing an empty
  cluster. `vss-server-<network>` keeps `wants` and `after` on its
  PostgreSQL unit, so while PostgreSQL fails it cannot connect or bind
  its TCP listener.
- `/run` (outside a unit's own `RuntimeDirectory` and declared
  `ReadWritePaths`) and `/dev` (including `/dev/shm`, `/dev/mqueue` and
  `/dev/hugepages`) are read-only inside either unit, core dumps are
  off (`LimitCORE=0`), and its System V IPC and message queues live in
  a private IPC namespace. Privileged `+` `ExecStartPre` commands
  (`check-legacy`, `makeRepo`) run with `HOME=/var/empty`.
- While any `vss-server.<network>` or `rgs.<network>` is enabled,
  `nix/resolver-mask.nix` masks `/run/nscd`, `/run/systemd/resolve`,
  `/run/dbus` (and `/run/avahi-daemon` when `services.avahi.enable`)
  with `InaccessiblePaths` inside `vss-server-<network>`,
  `vss-<network>-postgresql` and its `-backup`/`-backup-check` units.
  Mount-point directories are created with create-only `:`
  `tmpfiles.d(5)` prefixes so existing `nscd` and `systemd-resolved`
  ownership is preserved; when `services.nscd.enable`, `nscd` sets
  `RuntimeDirectoryPreserve=true` (and removes `/run/nscd/nscd.pid`
  with `HOME=/var/empty` before start when `!enableNsncd`).
  `vss-server-<network>` (like `rgs-<network>-http` in spec 04) keeps
  `AF_INET` and `AF_INET6` without `IPAddressDeny`, so resolver masking
  blocks Unix-socket resolvers and D-Bus alone on those HTTP units;
  direct IP DNS remains reachable on the network, whereas PostgreSQL and
  its backup/check units run with `PrivateNetwork=true` and
  `IPAddressDeny=any` except when `backup.type = "s3"` (below, where
  resolver sockets are unmasked for endpoint DNS while `-/run/dbus`
  stays masked). Importing
  `nixosModules.default` with zero services enabled leaves host
  `tmpfiles` and `nscd` untouched.
- Logs go to the journal alone, at `logLevel` (default `info`). A failed
  get, put or list appears only from `debug`, a failed delete only from
  `trace`.
- A cluster the module creates has 1 MiB WAL segments (initdb's
  `--wal-segsize=1`): an `archiveTimeout` switch writes out the rest of
  its segment on the cluster's disk, so a switch writes up to 1 MiB
  rather than 16 (Evidence).
- With `backup.enable` (default off), PostgreSQL archives every WAL
  segment through pgBackRest, zstd-compressed, using `backup.type`:
  - `"posix"` (default): archives to `backup.directory` (required, must
    be `null` for `"s3"`). The directory is 0700 and owned by
    `vss-<network>-postgresql`; pgBackRest writes 0640 files and 0750
    directories inside it. `backup.s3` must be `null`.
  - `"s3"`: archives to an S3-compatible bucket over TLS (`backup.s3`:
    `bucket`, `endpoint` (`host[:port]` or `https://host[:port]`, no
    URL path or non-HTTPS scheme), `region`, `path` (default `"/"`, no
    `//` or trailing slash), `uriStyle` default `"host"` (fails
    evaluation with an IP endpoint or dotted bucket name; use `"path"`
    for those), `keyFile`, `secretKeyFile`, optional public
    `caCertFile` readable by `vss-<network>-postgresql`, for example
    mode `0644`). TLS verification stays enabled (no disable option).
    `backup.directory` must be `null` and `backup.encryption.enable`
    must be `true`. PostgreSQL and its backup/check units drop
    `PrivateNetwork` and `IPAddressDeny`, unmask resolver sockets while
    keeping `-/run/dbus` masked, and allow `AF_UNIX`, `AF_INET`, and
    `AF_INET6` so pgBackRest can reach the S3 endpoint; the backup and
    check jobs also `Wants`/`After` `network-online.target`; PostgreSQL
    still passes `-c listen_addresses=` and `--auth-host=reject` (Unix
    socket only).
  A segment with writes is closed and archived after
  `backup.archiveTimeout` seconds (default 60), so the repository trails
  the cluster by at most that, from the moment PostgreSQL starts: the
  module runs a `CHECKPOINT` after each start.
- For every backup configuration (plaintext POSIX, encrypted POSIX, and
  S3), `pgbackrest.conf` sets `cmd=` to
  `pgbackrest-vss-<network>-postgresql-cmd` so `restore_command` runs
  that shim under `vss-<network>-postgresql.service` or directly
  outside systemd. For `archive-get`, the shim passes through exit `0`
  and `1` (absent WAL) and maps any other error to exit `255` so
  PostgreSQL aborts recovery instead of promoting a rolled-back store.
- With `backup.encryption.enable` (default `false`; required for
  `type = "s3"`), pgBackRest encrypts backups and archived WAL
  client-side with `repo1-cipher-type=aes-256-cbc`. `passphraseFile`
  (required when enabled, must be `null` when disabled), `keyFile`,
  `secretKeyFile`, and `caCertFile` must be absolute paths outside
  `/nix/store` without `%` (so `LoadCredential=` expands no specifier).
- When encryption or S3 is enabled, `vss-<network>-postgresql`,
  `-backup`, and `-backup-check` receive secrets via systemd
  `LoadCredential=`. Under systemd, `pgbackrest-vss-<network>-postgresql-cmd`
  loads `$CREDENTIALS_DIRECTORY` into `PGBACKREST_REPO1_*` and exits
  `255` if any credential file is missing, unreadable, or empty;
  outside systemd it preserves inherited `PGBACKREST_REPO1_*`. Local
  pgBackRest workers run the real binary (`cfgBin()`) directly and
  inherit `PGBACKREST_REPO1_*` from `runuser`.
- `vss-<network>-postgresql-backup.service`, on `backup.schedule`
  (default daily; a run missed while the host was off starts at boot),
  takes a full backup, keeps the newest `backup.retention` (default 7)
  and the WAL back to the oldest of them, then verifies the repository
  and fails if pgBackRest reports any damage.
- `vss-<network>-postgresql-backup-check.service`, a minute after it is
  activated and hourly, takes a full backup if the repository has none,
  forces a WAL switch and waits for that segment to arrive, and fails
  unless pgBackRest's status is ok.
- Neither job starts PostgreSQL: while it is stopped, as during a
  restore, they fail. They never run at once: one waits for the other.
- For `type = "posix"`, PostgreSQL starts without a mount that holds
  `backup.directory`, and orders itself after it at boot (from systemd's
  documentation; the VM test breaks the mount at runtime only); the
  backup and the check require that mount and fail without it.
- `psql-vss-<network>` runs `psql` on the cluster's socket and the
  database `vss_<network>`, pager off. Run as root, it clears the
  environment but `HOME=/var/empty` and `TERM` (`dumb` if unset or
  holding anything but letters, digits and `._+-`) and runs as
  `vss-<network>`; otherwise it runs as the caller, whom peer auth must
  admit. `vss-<network>` owns `vss_<network>`, so the session reads and
  writes every client's store.
- `pgbackrest-vss-<network>-postgresql` runs pgBackRest with this
  cluster's config and stanza. Root may invoke it: it runs pgBackRest as
  `vss-<network>-postgresql`, never as root. For plaintext POSIX, root's
  environment is cleared but `HOME=/var/empty`, and any other caller
  runs it as themselves. When encryption or S3 is enabled, invoking it
  outside systemd requires root: root clears every exported environment
  variable in bash (setting
  only `HOME=/var/empty` and `PATH`, even if `CREDENTIALS_DIRECTORY` or
  `PGBACKREST_*` is inherited) before reading secret files in bash and
  handing them to `runuser --preserve-environment`, leaving no secrets
  in `argv` and never running pgBackRest as root.
- For `type = "posix"`, a `backup.directory` that overlaps `/tmp`,
  `/var/tmp`, `/run`, the state or blocks directory of any service this
  flake runs on the host (including `/var/lib/private/*` for
  `DynamicUser` units and `ldk-server-<network>-rpc-password` when
  auto-generated), or another cluster's backup directory, or that has a
  `.` or `..` component, fails evaluation. With backups off, the units
  are those of a module without the option.

## Boundaries

The module owns vss-server, its PostgreSQL instance and the firewall rule
for its port. It does not own:
- admission: signature auth isolates storage by key but lets any key
  create storage, so the interfaces named are the gatekeeper and the host
  decides what reaches them;
- TLS, rate limiting and authentication beyond signatures;
- two hosts sharing the same S3 bucket, `path`, and stanza name: each
  cluster requires its own bucket or `path` prefix;
- keeping or recovering a repository cipher passphrase: losing
  `passphraseFile` makes all encrypted backups unrecoverable, and
  switching an existing plaintext repository to encrypted requires a
  fresh repository and stanza;
- anything beyond `backup.directory` for `type = "posix"`: the host
  ships the repository off-site with a tool of its choice, reading as
  root or as `vss-<network>-postgresql`, and the disk under it is the
  host's. The host declares its mount as a systemd mount unit
  (`fileSystems`) with `nofail`: without the unit the jobs' requirement
  binds only to the root mount, and without `nofail` a missing disk
  stops the boot at `local-fs.target`; `x-systemd.device-timeout`
  bounds how long PostgreSQL waits for a dead disk at boot. Off-site
  loss is bounded by the tool's interval. A copy restores the newest
  backup it holds whole, with the WAL it holds (inferred, Evidence), so
  the tool skips `*.pgbackrest.tmp` files and does not run across the
  backup's schedule;
- upgrading a cluster to a new PostgreSQL major version;
- converting a cluster made with other WAL segments: `pg_resetwal
  --wal-segsize=1` on the cleanly stopped cluster, then a fresh
  repository, since the old one's WAL has the old size and the change
  can reuse archived segments' names (Evidence).

While `firewall.managed` is on (default `true`), it checks
`networking.firewall.enable`, not that a firewall started or what else
the host opens in it: a port allowed on every interface, or a trusted
interface, admits vss-server's port too. Setting `firewall.managed =
false` skips that check and leaves all filtering to the host unverified.
It assumes the client encrypts values and obfuscates keys, as ldk-node
does, since the server stores what it is sent.

## Failure modes

- PostgreSQL exits or crashes: it restarts (an explicit `systemctl stop`
  leaves it down), and vss-server keeps running and reconnects on its
  next request. Requests in between fail, and the client sees the error.
- PostgreSQL cannot start (a permanent fault, the version guard): after
  five starts in a window of five full start-and-stop cycles the unit is
  failed and shows in `systemctl --failed`. vss-server gives up after
  five starts in a minute.
- The cluster is lost without backups: every node's state in it is
  lost, and a node that restores from VSS sees an empty store. On
  mutinynet that costs test coins; on mainnet it would cost channel
  state.
- The cluster is lost with backups: the restore below brings back every
  write up to the last archived segment. Writes after it are lost: up to
  `archiveTimeout`, plus the segment still open if `pg_wal` went with
  the cluster.
- A restore costs a client that wrote after the restore point more than
  those writes (inferred from rust-lightning, Evidence): its stored
  ChannelManager is normally behind its monitors, so at startup LDK
  force-closes and broadcasts the monitor's newest commitment, which the
  client has since revoked, and BOLT 5 lets the peer take the channel.
  Otherwise it refuses to start or aborts at reconnect. Such a client
  must not start against the restored store; it recovers by LDK's
  procedure (an empty ChannelManager and no monitors, after the peer
  force-closes). A client cannot detect the rollback itself: ldk-node
  writes every key unconditionally.
- Missing backup secret file (`passphraseFile`, `keyFile`, or
  `secretKeyFile`): unlike an unmounted POSIX backup disk, systemd's
  `LoadCredential=` fails `vss-<network>-postgresql.service` (and its
  backup/check jobs) at `ExecStartPre` with `status=243/CREDENTIALS`.
- Archive or S3 failure during `archive-get` recovery replay (or a
  missing, unreadable, or empty credential file in
  `pgbackrest-vss-<network>-postgresql-cmd`): the shim maps any exit
  other than `0` or `1` to `255` so PostgreSQL aborts recovery with
  `FATAL` and keeps `recovery.signal` instead of treating the error as
  absent WAL and promoting a stale store. Each failed recovery start
  counts toward PostgreSQL's `startLimitBurst = 5`, so an S3 outage that
  exhausts the burst leaves the unit failed after S3 returns until
  `systemctl reset-failed`.
- Switching an existing plaintext repository to encrypted fails loudly
  in pgBackRest (exit `95`, `CryptoError`); create a fresh repository
  and stanza instead.
- Restore: `systemctl stop vss-server-<network> vss-<network>-postgresql`;
  move the damaged `/var/lib/vss-<network>-postgresql/<major>` aside if
  it is still there; run `pgbackrest-vss-<network>-postgresql restore`
  as root, which takes the newest backup and
  replays every archived segment; `systemctl start
  vss-<network>-postgresql` and then `vss-<network>-postgresql-backup`,
  since the restored cluster starts a new timeline. Start
  `vss-server-<network>` only once every client that wrote after the
  restore point has been told not to start its node.
- Migrating from the legacy singleton (`vss-server` / `vss-postgresql`
  at `/var/lib/vss-postgresql`) to `services.lsp.vss-server.<net>`
  without serving an empty store:
  1. Stop `vss-server.service`. Do not restart it on the old cluster.
  2. While `vss-postgresql.service` is still running, dump with peer
     auth (mode `0600`) using the running unit's PostgreSQL binary, and
     confirm `pg_dump` exits 0 before continuing (a truncated dump can
     still load cleanly):
     `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-postgresql)/exe")")`
     `(umask 077; runuser -u vss-postgresql -- "$PG_BIN/pg_dump" --host=/run/vss-postgresql --dbname=vss --no-owner --no-privileges > /root/vss-migration.sql)`
  3. Stop `vss-postgresql.service`. Leave `/var/lib/vss-postgresql` in
     place through step 4 so the orphan guard prevents initializing an
     empty cluster.
  4. Update the NixOS config from `services.lsp.vss-server` to
     `services.lsp.vss-server.<net>`. Carry over `port` (only `mainnet`
     keeps `8080`; `regtest` defaults to `18080`, `mutinynet` to `38080`,
     `testnet4` to `48080`, and `signet` to `58080`), `bindAddress`, and
     `firewall`, and set a fresh `backup.directory` so the old backup
     repository stays untouched until the first new backup completes.
     Run `nixos-rebuild switch`; expect a non-zero exit because the
     orphan guard intentionally fails `vss-<net>-postgresql.service`, so
     `vss-server-<net>.service` never binds or serves an empty store.
  5. Stop `vss-server-<net>.service` and `vss-<net>-postgresql.service`,
     move `/var/lib/vss-postgresql` aside
     (`mv /var/lib/vss-postgresql /root/vss-postgresql.pre-network.bak`),
     reset start-limit counters on both units
     (`systemctl reset-failed vss-<net>-postgresql.service vss-server-<net>.service`),
     and start `vss-<net>-postgresql.service`.
  6. Restore atomically as `vss-<net>` via peer auth before
     `vss-server-<net>` creates `vss_db`:
     `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-<net>-postgresql)/exe")")`
     `runuser -u vss-<net> -- "$PG_BIN/psql" --host=/run/vss-<net>-postgresql --dbname=vss_<net> --single-transaction --set=ON_ERROR_STOP=1 < /root/vss-migration.sql`
  7. Only after step 6 exits 0, start `vss-server-<net>.service`, verify
     reads, and run `systemctl start vss-<net>-postgresql-backup-check.service`
     (do not wait for the hourly timer if its boot run already failed in
     step 4) to confirm the first full backup completes before retiring
     old backups.

  Do not reboot or run `nixos-rebuild` anywhere between steps 1 and 7
  (recovery below is inferred, untested):
  - Between steps 1 and 4, the boot generation still enables the legacy
    `vss-server.service`; if it starts at any point after step 2's dump,
    clients may write newer rows, so stop `vss-server.service` and repeat
    from step 2 before continuing.
  - Between steps 5 and 7, once `/var/lib/vss-postgresql` is moved aside
    and the new cluster initializes, a reboot or rebuild before step 6
    finishes auto-starts `vss-server-<net>.service` on an empty database
    and may let the backup check tie the fresh `backup.directory` to the
    empty cluster's system identifier. If that happens, stop
    `vss-server-<net>.service`, `vss-<net>-postgresql.service`, and both
    backup timers/jobs (`vss-<net>-postgresql-backup.{timer,service}` and
    `vss-<net>-postgresql-backup-check.{timer,service}`), remove the empty
    `/var/lib/vss-<net>-postgresql`, move the contents of the new
    `backup.directory` aside (never the legacy repository), and resume at
    step 5's `reset-failed` (skipping the already-completed `mv`).
  - If step 4 enables multiple networks that had clients on the
    singleton, stop every enabled `vss-server-<net>.service` and
    `vss-<net>-postgresql.service` first, move `/var/lib/vss-postgresql`
    aside once, then run step 5's `reset-failed`/start and step 6 for
    every such network before starting their `vss-server-<net>.service`
    units in step 7.
- Archiving fails (the directory unwritable or missing, its disk full):
  PostgreSQL keeps the segments in `pg_wal` and retries, VSS keeps
  serving, and the check fails within the hour. `pg_wal` grows on the
  cluster's disk until archiving resumes.
- The repository's disk is not mounted: PostgreSQL starts and VSS
  serves; archiving fails, leaving at most an empty directory on the
  disk beneath, since only the jobs, which require the mount, create a
  repository (`pgbackrest-vss-<network>-postgresql stanza-create` run by
  hand meanwhile would make one there); the check fails on its next run,
  within the hour, with "Dependency failed". Once the disk is mounted,
  archiving catches up without a restart, but until PostgreSQL restarts
  the whole remounted disk is writable to it wherever file modes allow:
  the mount reaches its namespace read-write.
- `package` declares `signatureAuth` without `sigs`: with no JWT key,
  vss-server exits at start with "No authentication method
  configured", and systemd gives up after five starts in a minute;
  built with `--cfg noop_authorizer`, it serves without auth instead.
  Both inferred from source (Evidence), untested.
- The repository is damaged: the backup unit fails after its backup,
  with pgBackRest's report (`status: error`) or error in its journal.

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
- The authorizer, read 2026-12-13: with `jwt`, JWT only when `rsa_pem`
  is set, else signatures with `sigs`, else an exit with "No
  authentication method configured" (server/src/main.rs:92-131);
  `rsa_pem` comes from `VSS_JWT_RSA_PEM` or the config file
  (server/src/util/config.rs:10,163-166), and the file only when its
  path is the first argument (server/src/main.rs:40-45). Under
  `--cfg noop_authorizer`, with no authorizer configured, it serves
  through `NoopAuthorizer`, warning "No authentication method
  configured, all storage with the same store id will be commingled."
  (server/src/main.rs:119-125), reached only while no JWT authorizer is
  set and no `sigs` build has set signatures (:111-117). Upstream's
  docs build that mode,
  `RUSTFLAGS="--cfg noop_authorizer" cargo run --no-default-features`,
  "Do not expose this mode outside a local test environment"
  (docs/getting-started.md:122-125), and so do its CI workflows
  (.github/workflows/server-tests.yml:50). NixOS merges
  `systemd.globalEnvironment` into each unit's environment
  and writes only its non-null values (nixos/lib/systemd-lib.nix:
  792-797, nixpkgs 3457b69a).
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
- Inferred from those: while `firewall.managed` is on (default), a
  firewalld host with `networking.firewall.enable` on can bind
  vss-server beyond loopback but cannot name interfaces; with it off,
  `firewall.interfaces` would reach no backend. Setting
  `firewall.managed = false` opts out when an external firewall filters
  the port.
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

Backups, read 2026-12-04 unless stated. ldk-node 179b4b26 and
rust-lightning d7a98064 are the revisions lightningdevkit/ldk-server
ceb326f4 locks; pgBackRest 2.58.0 is nixpkgs 3457b69a's
(pkgs/by-name/pg/pgbackrest/package.nix:23), read in its source.
- ldk-node writes every key with version -1 and no global version:
  src/io/vss_store.rs:568,576 (deletes :614); reads drop the stored
  version (:551). vss-server resets a key's version to 1 on each such
  write: impls/src/postgres_store.rs:397,470-476. The protocol leaves
  global versioning to clients that store it: api/src/proto/vss.proto:50-67.
- A ChannelManager stale against its monitor: "The channel will be
  force-closed and the latest commitment transaction from the
  ChannelMonitor broadcast": lightning/src/ln/channelmanager.rs:19619-19647,
  carried out by chain/channelmonitor.rs:4365-4378. A monitor stale
  against the manager fails the read with `DangerousValue`
  (channelmanager.rs:19991-20006). Proof at reconnect that the node is
  behind panics before any broadcast: ln/channel.rs:10825-10838.
- Inferred from those: monitors persist before each message and the
  manager lazily, so a store restored to before a client's last channel
  update holds a monitor whose newest commitment the client has revoked.
- BOLT 5, "Revoked Transaction Close Handling": "the other node in the
  channel can use its revocation private key to claim all the funds
  from the channel's original funding transaction"; "Failing a Channel",
  Requirements: "if the node knows or assumes its channel state is
  outdated: MUST NOT broadcast its *last commitment transaction*."
  lightning/bolts 191462825ae3.
- `archive_timeout`: "archived files that are closed early due to a
  forced switch are still the same length as completely full files ...
  settings of a minute or so are usually reasonable": PostgreSQL 18
  docs, 19.5.3 Archiving. A switched segment's remainder is zeroed for
  compressibility: src/backend/access/transam/xlog.c:1324-1349
  (PostgreSQL 18.7). An all-zero 16 MiB segment is 541 bytes under zstd
  level 3 (measured).
- `archive_timeout` forces no switch until the checkpointer first wakes
  after a start: with writes every 5 s and no checkpoint, PostgreSQL 18.7
  (and 17) switched no segment in three minutes, then every 10 s once a
  `CHECKPOINT` ran, and first at 30 s under `checkpoint_timeout = 30`
  (run locally); in the VM, no switch came in the 46 s after boot.
  Inferred: the checkpointer's first sleep is sized while recovery is
  still in progress, when the archive timeout is skipped
  (src/backend/postmaster/checkpointer.c:571-582), so it lasts
  `checkpoint_timeout`, five minutes by default.
- pgBackRest sets its umask to 0000 and writes repository files 0640
  and directories 0750 (`neutral-umask`, default on:
  src/build/config/config.yaml:852-855, src/build/help/help.xml:320);
  the VM test reads those modes.
- pgBackRest connects by libpq to `pg1-socket-path` (src/db/helper.c:35);
  `archive-push` takes no lock (src/build/config/config.yaml,
  `archive-push`); repository files are written to
  `*.pgbackrest.tmp`, synced and renamed (src/storage/posix/write.c:
  200-225), and a backup's manifest last (src/command/backup/backup.c:
  2463-2470); `verify` writes its report only under `--output=text`
  (its default is `none`: src/build/config/config.yaml, `output`), only
  when it counts damage, and exits 0 either way
  (src/command/verify/verify.c:1853-1886; a backup file with a wrong
  checksum gave `status: error` and exit 0, run locally); a WAL segment
  it cannot parse is an error exit instead; `restore` creates a missing
  data directory (src/command/restore/restore.c:1167).
- `tests/vss-server-backup.nix`, 2026-12-04: the check's first run takes
  the first backup; a write after it reaches the repository in about 10
  s with `archiveTimeout = 10`, unforced; with PostgreSQL stopped the
  backup unit fails and PostgreSQL stays stopped; after the cluster is
  deleted and restored, vss-server returns both writes; a backup file
  with a wrong checksum fails the backup unit with `status: error`, and
  an unparsable WAL segment with `ERROR: [029]`; after a restart of
  PostgreSQL, a write reaches the repository within 60 s (a run with the
  module's `CHECKPOINT` removed timed out there); the backup and the
  check started together both finish (a run with the module's lock
  removed failed the check with `ERROR: [050]: unable to acquire
  lock`), since
  pgBackRest's own locks do not wait (src/common/lock.c:198,
  `LOCK_NB`).
- `tests/vss-server-backup.nix` keeps the repository on a second disk;
  with that disk's mount broken, PostgreSQL and vss-server start, a
  write is accepted, PostgreSQL logs "archive command failed", no file
  appears under the mount point, and the check fails with "Dependency
  failed"; mounted again, the write's segment reaches the repository
  under the same PostgreSQL process, whose mount namespace then shows
  the disk at the mount point read-write over the old bind, 2026-12-04.
- `WantsMountsFor=` is `RequiresMountsFor=` with `Wants=` in place of
  `Requires=`: systemd.unit(5), systemd 260.5 (man/systemd.unit.xml:
  950-956).
- The maintainer's desktop, 2026-12-05, 16 h after archiving began: 948
  segments archived in 956 minutes, so `archiveTimeout` switched one
  nearly every minute; the repository 753M, of which the two full
  backups are 9.4 and 10 MB, so about 1.1 GB of WAL a day after zst;
  the cluster 37.9 MB, the `vss` database 15 MB; `pg_stat_wal` 4,859 MB
  in 11 days 21 h since initdb, 257,084 full-page images among 6.2M
  records. The WAL position moved 251,658,368 bytes (15 segments) in 15
  minutes: each switch skips to the segment's end, so it counts 16 MiB a
  minute whatever was written.
- The same host, 2026-12-05: a restore of the newest full backup into a
  scratch directory took 12.6 s, and replaying its 14 h of WAL (about
  860 segments) 50 s; the restored `vss_db` matched the live one on its
  164 rows and largest `sort_order`, and its newest `last_updated_at`
  was 60 s behind the live one. `pg_ctl -w` returns once recovery
  starts, before replay ends, even with `hot_standby` off.
- The same host, 2026-12-05, over five minutes (`pg_stat_user_tables`,
  `vss_db`): 6 to 9 small updates a minute, and in four of the minutes
  one 733,568-byte value rewritten (368 TOAST chunks inserted and 368
  deleted); at that rate about 0.85 GB a day, most of the 1.1 GB of WAL
  archived a day. ldk-node rewrites its BDK wallet's whole merged
  `tx_graph` under one key whenever a persist's change set touches it
  (src/wallet/persist.rs:180-183), and syncs the on-chain wallet every
  80 s by default (src/config.rs:28). Inferred: the value is one
  client's `tx_graph`, rewritten on each sync; its ciphertext does not
  compress.
- Inferred from those: a copy of the repository taken at any moment
  restores its newest whole backup with the WAL it holds; pgBackRest's
  documentation does not discuss copying a live repository.
- The maintainer's desktop, 2026-12-05, 19 h after archiving began, 16
  MiB segments: `pg_stat_io` counted 25.12 GB of WAL writes in context
  `normal` since initdb, 0.15 GB in `init` (checkpoints recycle
  segments), and 3.10 GB of relation writes, where `pg_stat_wal` had
  counted 4.9 GB of WAL records 3 h before (above). Inferred: most of
  the difference is the switches, one a minute, each writing out up to
  16 MiB: up to 24 GB a day on the cluster's disk at the default
  `archiveTimeout`, whatever the clients write.
- Run locally, 2026-12-06, PostgreSQL 18.7: one 1 kB update every 5 s
  for 120 s under `archive_timeout = 10`: `pg_stat_io` counted 193.3 MB
  of WAL writes in context `normal` with 16 MiB segments and 12.9 MB
  with `--wal-segsize=1`, for 12 and 13 segments archived; a switched
  segment holding one update was about 700 bytes under zstd level 3 at
  16 MiB and about 200 at 1 MiB.
- Run locally, 2026-12-06: a 16 MiB cluster stopped cleanly, then
  `pg_resetwal --wal-segsize=1`, started with 1 MiB segments and its
  rows intact, at segment `...60` where it had stopped in `...03`.
- initdb's `--wal-segsize` defaults to 16 MB, takes a power of 2 from 1
  to 1024, and "may be useful to adjust ... to control the granularity
  of WAL log shipping or archiving"; `pg_resetwal --wal-segsize` changes
  it on an existing cluster, but "some segment size changes can cause
  previous WAL file names to be reused": initdb(1), pg_resetwal(1),
  PostgreSQL 18.7.
- `tests/vss-server-backup.nix`, 2026-12-06: an archived segment
  decompresses to 1,048,576 bytes.
- Read 2026-12-25 on systemd 262.2: `systemd.exec(5)` documents
  `ProtectSystem=strict` as mounting the hierarchy read-only except
  `/dev`, `/proc` and `/sys`, so `/run` is already read-only and listing
  it in `ReadOnlyPaths` is explicit (matching `bitcoinix`), while
  widening `ReadOnlyPaths` to `/dev` closes `/dev/hugepages`.
  `tmpfiles.d(5)` `:` prefixes on
  mode, user and group create missing directories without resetting
  existing ownership. In `src/core/namespace.c:1072-1081,2228-2230,
  2490-2496,2961-2971`, `ReadOnlyPaths=/dev` merges with
  `MOUNT_PRIVATE_DEV` and recursively remounts `/dev`, `/dev/shm` and
  `/dev/hugepages`, while `PrivateIPC=true` adds a separate
  `MOUNT_MQUEUEFS` entry at `/dev/mqueue` that sits in `deny_list` and
  stays writable unless `/dev/mqueue` is also listed in `ReadOnlyPaths`.
  `tests/vss-server.nix` (with
  `services.resolved.enable = true`) verifies `LimitCORE == 0`,
  read-only `/run`, `/dev/shm`, `/dev/mqueue` and `/dev/hugepages`
  (when present), mode `0` and empty listings for `/run/nscd`,
  `/run/systemd/resolve` and `/run/dbus` inside `nsenter -t <pid> -m`,
  `Permission denied` for `runuser -u vss-regtest -- ls /run/nscd`, preserved
  `/run/systemd/resolve` ownership after `systemd-tmpfiles --create`,
  waits for `nscd.service`, restarts `nscd` and `systemd-resolved`
  unconditionally, and verifies preserved `/run/nscd` and
  `/run/systemd/resolve` masks across `nscd`, `systemd-resolved` and
  `vss-server-regtest` restarts. `checks/flake-assertions.nix` (updated
  2026-12-25) checks `InaccessiblePaths` on `vss-server-mutinynet`,
  `vss-mutinynet-postgresql`, their `-backup` and `-backup-check` units,
  `vss-server-regtest`, `vss-regtest-postgresql`,
  `rgs-mutinynet-postgresql`, its `-backup` and `-backup-check` units,
  and `rgs-mutinynet-http`, and checks that zero enabled services leave
  `tmpfiles` and `nscd` untouched. Hardening patterns adapted from
  `bitcoinix/bitcoinix` `85ad9aa4` (MIT).
- Read 2026-12-25, vss-server at 406370659b56:
  `VSS_MAX_REQUEST_BODY_SIZE` is declared at
  `server/src/util/config.rs:6`; `MAXIMUM_REQUEST_BODY_SIZE` is
  `1024 * 1024 * 1024` (1 GiB), validated and defaulted at
  `server/src/vss_service.rs:25,35-51`; request bodies are read under
  `Limited::new(body, maximum_request_body_size)` after auth and
  rejected with `StatusCode::PAYLOAD_TOO_LARGE` (`413`) and
  `"Request body too large"` at `server/src/vss_service.rs:219-233`.
  `init_database` runs unquoted `format!("{} {};", INIT_DB_CMD, db_name)`
  (`CREATE DATABASE {db_name};`) at `impls/src/postgres_store.rs:191`,
  so database names use underscores (`vss_<network>`) rather than
  hyphens.
- `tests/vss-server.nix` (2026-12-25) verifies coexistence of
  `vss-server-regtest` (`18080`, `vss_regtest`) and `vss-server-mainnet`
  (`8080`, `vss_mainnet`), authenticated `putObjects` over `1024` bytes
  returning HTTP `413` on `mainnet` and `200` on `regtest`, and the
  7-step live-switch migration from `/var/lib/vss-postgresql/18` via a
  NixOS `specialisation`: switching with `/var/lib/vss-postgresql` in
  place exits non-zero, leaves `/var/lib/vss-regtest-postgresql/18/PG_VERSION`
  and the fresh `/var/backups/vss-regtest` absent, leaves the legacy
  backup directory ownership untouched, and keeps port `8080` unbound;
  steps 5 to 7 restore the row, serve it from `vss-server-regtest` on
  port `8080`, pass `vss-regtest-postgresql-backup-check.service` with
  a valid full backup in `/var/backups/vss-regtest`, and leave the
  legacy backup directory owner and marker unchanged.
- `checks/address-tests.nix` (2026-12-25) pins `nix/address.nix` IPv4,
  IPv6, RFC 5952 canonicalization, loopback/wildcard detection, CIDR
  validation, and rejection of IPv4-mapped IPv6 (`::ffff:0:0/96`).
  `tests/ipv6-listeners.nix` (2026-12-25) verifies `vss-server-regtest`
  on `[::1]:18080`, and on `bindAddress = "::"` observes a dual-stack
  socket (`*:18080`, accepting both `[::1]` and `127.0.0.1` under
  Linux's default `net.ipv6.bindv6only=0`).
- Read 2026-12-25, pgBackRest 2.58.0 source:
  `repo1-s3-endpoint` parses host/port with HTTPS as default protocol
  (`src/storage/s3/helper.c:34-38`), and TLS verification stays enabled
  with optional `repo1-storage-ca-file` (`src/storage/s3/helper.c:119`).
  `PGBACKREST_*` environment variables map directly to lowercase `-`
  config keys (`src/config/parse.c:1967-1987`), so cipher passphrase
  and S3 keys need not appear in `pgbackrest.conf`. Global `cmd`
  overrides the binary written to PostgreSQL's `restore_command`
  (`src/config/parse.auto.c.inc:1525-1543`,
  `src/command/restore/restore.c:1536-1540`); local workers run
  `cfgBin()` directly (`src/protocol/helper.c:221`). `repo-symlink` is
  a POSIX-only option (`src/config/parse.auto.c.inc:9860-9885`), though
  unresolved config-file options are ignored
  (`src/config/parse.c:2391-2395`). `repo1-path` rejects `//`
  (`src/config/parse.c:2625-2629`). `archive-get` exits `1` when a
  segment is absent and with its error code on real failures such as
  `49` (`HostConnectError`), `95` (`CryptoError`), and `101`
  (`ServiceError`) (`src/command/exit.c:138`,
  `src/common/error/error.auto.c.inc:30,65,71`); `src/info/info.c:233`
  hints `is or was the repo encrypted?` on `CryptoError` (`95`), and bad
  S3 credentials abort `restore` with `BackupSetInvalidError` (`75`)
  after `ProtocolError: HTTP request failed with 403` on `backup.info`.
  PostgreSQL's `restore_command` aborts recovery only on a signal or a
  shell error (`runtime-config-wal.html`), verified for exit `255` by
  `tests/vss-server-backup-s3.nix`.
- `tests/vss-server-assertions.nix` (2026-12-25) pins rejection of
  `/nix/store` and `%` paths for `passphraseFile`, `keyFile`,
  `secretKeyFile`, and `caCertFile`, strict `s3.endpoint` and `s3.path`
  validation, rejection of `s3.uriStyle = "host"` with IP endpoints or
  dotted bucket names, all `backup.type`/`encryption`/`s3`/`directory`
  assertions, `network-online.target` ordering on S3 jobs only,
  `LoadCredential=` on all three units, POSIX vs S3 network isolation
  (PostgreSQL keeping `-c listen_addresses=`), and `pgbackrest.conf`
  contents without secrets or `repo1-symlink` on S3.
- `tests/vss-server-backup.nix` (2026-12-25, `encrypted` node) and
  `tests/vss-server-backup-s3.nix` (2026-12-25, local TLS `versitygw`
  v1.12.0 with `endpoint = "127.0.0.1:7070"`, `path = "/lsp-vss"`,
  `uriStyle = "path"`, and `0644` `caCertFile`; DNS resolution and
  `uriStyle = "host"` inside the relaxed sandbox are inferred rather
  than VM-tested) verify full backup, post-backup row WAL archiving,
  restore under `strace -f -e trace=execve` showing a `restore:local`
  worker with zero secrets in `argv`, WAL replay reading both pre- and
  post-backup rows, `archive-get` errors during replay aborting
  recovery with exit `255`/`FATAL` and preserving `recovery.signal`
  (bad S3 credentials during live recovery, plus stopped `versitygw`
  with `--io-timeout=1` yielding `RepoInvalidError` `103` wrapping
  `HostConnectError`, `src/command/archive/get/get.c:501`, mapped to
  `255` in the shim), wrong passphrase during `restore` exiting `75`
  (`FormatError`, `no backup set found to restore`),
  plaintext-to-encrypted `check` exiting `95` with
  `is or was the repo encrypted`, bad S3 credentials exit `75` with
  `HTTP request failed with 403`, non-root refusal, root ignoring an
  inherited `CREDENTIALS_DIRECTORY`, missing/empty credential refusal
  (`1` in wrapper, `255` in shim on `archive-get`), missing secret
  `status=243/CREDENTIALS` on `ExecStartPre` for all three units,
  canary-tested zero-secret scan across unit scripts/configs/unit
  files/journal, and `systemd-analyze security` (`--threshold=14` on
  all three S3 units; `--threshold=5` on both POSIX nodes).
- `checks/flake-assertions.nix` (2026-12-25) pins that a POSIX
  `backup.directory` overlapping `bitcoind` (`dataDir` or `blocksDir`,
  including trailing slashes, `//`, `.`/`..`, and `/`), `esplora`,
  `fulcrum`, `ldk-server` (and its auto-password generator state only
  when auto-generated), or `regtest-payer` fails evaluation with an
  assertion naming both paths, while `type = "s3"` skips POSIX overlap
  checks.
- Checked 2026-12-26: `tests/vss-server.nix` verifies
  `psql-vss-<network>` for root (ignoring inherited `PGUSER`,
  `PGDATABASE` and `HOME`) and for `vss-<network>`, table creation and
  insert through it, `nobody` refused with `role "nobody" does not
  exist`, and root's `pgbackrest-vss-regtest-postgresql check` passing
  peer auth with `PGBACKREST_REPO1_PATH` set in its environment.

## Open questions

- A synchronous replica, which loses no committed write, before the
  store holds mainnet channel state: any rollback costs the clients
  active in its window.
- Rollback detection in ldk-node: send and persist `global_version`, and
  compare it before reading channel state.
- Archived WAL grows with each client's wallet history times its sync
  rate, since ldk-node rewrites the whole `tx_graph` (Evidence): most of
  1.1 GB a day for one client's 733 KB. Writing only the change would be
  a client-side change.
- A patch scoping `logLevel` to vss-server's own crates, if the journal's
  size at `debug` becomes a problem.
