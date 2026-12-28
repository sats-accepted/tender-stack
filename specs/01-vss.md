# Spec 01: VSS

## Motivation

The first caller is a Lightning node on ldk-node that keeps its durable
state in VSS through `Builder::build_with_vss_store`. That method speaks
vss-server's signature auth, and the node passes a fixed store id and no
extra headers. `nixosModules.vss-server` runs lightningdevkit/vss-server
for the node, on a host that the node reaches over the LAN.

Rejected:
- The host's `services.postgresql`. A host has one instance, so VSS would
  share its version, upgrades and roles with everything else the host
  runs.
- JWT auth. vss-server verifies tokens but issues none, so JWT needs an
  issuer that nobody runs yet.
- DynamicUser for either unit. On first boot, initdb could not resolve
  its own uid. PostgreSQL's peer auth resolves vss-server's uid to a name
  the same way, so it would fail too (inferred). See the module's commit
  message, `git log --grep DynamicUser`.
- Nightly `pg_dump` for backups. It loses up to a day of writes, and a
  store restored to any earlier point can make a client broadcast a
  revoked commitment (see Failure modes).
- Archiving with PostgreSQL's own `archive_command` and `pg_basebackup`.
  This repository would then have to write and test the shell for the
  durable copy, idempotent re-push, history files, retention and
  verification. pgBackRest already does each of these.
- nixpkgs' `services.pgbackrest`. It has one global config and is tied to
  `services.postgresql`.
- Unencrypted or default-on off-site shipping. Off-site storage stays
  opt-in (`backup.type = "s3"`). It requires TLS with verification always
  enabled, and client-side AES-256-CBC encryption so that the storage
  provider never holds plaintext.

## Behaviour

- Options live under `services.lsp.vss-server.<network>` for a fixed set
  of networks. Each network has its own default HTTP port:
  - `mainnet`: `8080`
  - `regtest`: `18080`
  - `mutinynet`: `38080`
  - `testnet4`: `48080`
  - `signet`: `58080`

  Default ports in `32768-60999` fall inside Linux's default
  `ip_local_port_range` (spec 07). A host that uses one should reserve it
  in `net.ipv4.ip_local_reserved_ports` or override `port`.
- The top-level `services.vss-server` option is removed. Setting it fails
  evaluation through `mkRemovedOptionModule`, and the error points to
  `services.lsp.vss-server.<network>` and to this spec's migration steps.
- `vss-server-<network>` listens on `bindAddress:port`, on loopback by
  default. The API is under `/vss`. `/metrics` answers without auth.
- `maxRequestBodySize` (`types.nullOr (types.ints.between 1 1073741824)`,
  default `null`) sets `VSS_MAX_REQUEST_BODY_SIZE` when it is not null.
  When it is null, the variable stays unset and upstream's 1 GiB ceiling
  applies. A request whose body exceeds the limit returns HTTP `413`
  after auth (Evidence).
- `/vss/getObject`, `/vss/putObjects`, `/vss/deleteObject` and
  `/vss/listKeyVersions` need a signature-auth header. Any other path
  except `/metrics` answers 400.
- `package` is the build the unit runs, as its `bin/vss-server`. It
  defaults to `packages.vss-server`, or to a build from the host's `pkgs`
  when `services.lsp.useVersionLockedPkgs` is `false`. Runtime helpers
  (`postgresql_18`, `pgbackrest`, `coreutils`, `util-linux`, and `jq`)
  always come from the host's `pkgs`.
- `package` must declare `passthru.lsp.signatureAuth`. Evaluation fails,
  naming `package`, for a package that does not. The declaration says the
  build has `sigs`. A build without `sigs` exits at start, unless it is
  built with `--cfg noop_authorizer`. With that flag and no JWT key, it
  serves every request without auth, and clients that use the same store
  id share the same data (Evidence). So the module guarantees signature
  auth only as far as the declaration is true. The default package
  declares it and is built with the `sigs` feature alone, so no JWT key
  can switch its scheme.
- A build that also has `jwt` switches to JWT when `VSS_JWT_RSA_PEM`
  reaches it. For each enabled network, evaluation fails, naming the
  route, if any of these mentions the variable:
  - `systemd.services.vss-server-<network>.environment`
  - `systemd.globalEnvironment` (a null in the unit's environment masks
    the global value)
  - `systemd.settings.Manager.DefaultEnvironment`
  - the unit's `Environment=` or `PassEnvironment=`

  Evaluation also fails if the unit has an `EnvironmentFile=`, because
  evaluation cannot see its contents. Disabled networks are not
  inspected. The module passes vss-server no config file, which is the
  key's other source. Evaluation cannot see a key set at runtime in the
  manager's environment (`systemctl set-environment`).
- The firewall admits `port` only on the interfaces in
  `firewall.interfaces`. `bindAddress` accepts IPv4 addresses and
  non-link-local IPv6 addresses. It excludes IPv4-mapped IPv6
  `::ffff:0:0/96` and unscoped link-local `fe80::/10` (spec 02 Evidence),
  and `nix/address.nix` validates it. Naming an interface while
  `bindAddress` is on loopback fails evaluation.
- `firewall.managed` defaults to `true`. While it is on, a `bindAddress`
  beyond loopback fails evaluation if `networking.firewall.enable` is
  off, even on a host that runs firewalld alone. Set
  `firewall.managed = false` to opt out for an external firewall. That
  setting forbids `firewall.interfaces`.
- PostgreSQL runs as `vss-<network>-postgresql.service`. It has no TCP
  listener, a private network namespace, and a `pg_hba` that uses peer
  auth on the socket and rejects TCP.
- `vss-server-<network>` runs as user and group `vss-<network>`. It
  connects through `/run/vss-<network>-postgresql` as role
  `vss-<network>`, which owns database `vss_<network>`. The database name
  has an underscore because upstream runs `CREATE DATABASE {db_name};`
  unquoted. Each start creates the role and the database if either is
  missing.
- PostgreSQL's dynamic shared memory is System V. The module sets it on
  the command line, so a cluster whose `postgresql.conf` says otherwise
  still starts.
- A cluster lives in `/var/lib/vss-<network>-postgresql/<major>`. If that
  directory holds no cluster and another directory beside it does,
  PostgreSQL refuses to start.
- A guard stops the legacy singleton cluster from being orphaned. Before
  `makeRepo` and `initdb`, a privileged `+` `ExecStartPre` with
  `HOME=/var/empty` checks two things:
  - `/var/lib/vss-<network>-postgresql/<major>/PG_VERSION` is absent.
  - Some `/var/lib/vss-postgresql/*/PG_VERSION` exists.

  If both hold, PostgreSQL exits 1 and names `/var/lib/vss-postgresql` and
  `specs/01-vss.md`. It neither chowns a backup directory nor initializes
  an empty cluster. `vss-server-<network>` keeps `wants` and `after` on
  its PostgreSQL unit, so while PostgreSQL fails, vss-server cannot
  connect or bind its TCP listener.
- Inside either unit, `/run` and `/dev` are read-only. Under `/run`, the
  unit's own `RuntimeDirectory` and its declared `ReadWritePaths` are the
  exceptions. `/dev` includes `/dev/shm`, `/dev/mqueue` and `/dev/hugepages`. Core
  dumps are off (`LimitCORE=0`). System V IPC and message queues live in
  a private IPC namespace. The privileged `+` `ExecStartPre` commands
  (`check-legacy`, `makeRepo`) run with `HOME=/var/empty`.
- While any `vss-server.<network>` or `rgs.<network>` is enabled,
  `nix/resolver-mask.nix` masks these paths with `InaccessiblePaths`:
  - `/run/nscd`
  - `/run/systemd/resolve`
  - `/run/dbus`
  - `/run/avahi-daemon`, when `services.avahi.enable`

  The mask applies inside `vss-server-<network>`,
  `vss-<network>-postgresql` and the `-backup` and `-backup-check` units
  of the latter. The module creates the mount-point directories with
  create-only `:` `tmpfiles.d(5)` prefixes, so existing `nscd` and
  `systemd-resolved` ownership is preserved. When `services.nscd.enable`,
  `nscd` sets `RuntimeDirectoryPreserve=true`, and when `!enableNsncd` it
  also removes `/run/nscd/nscd.pid` with `HOME=/var/empty` before start.
- `vss-server-<network>` (like `rgs-<network>-http` in spec 04) keeps
  `AF_INET` and `AF_INET6` without `IPAddressDeny`. On those HTTP units,
  resolver masking therefore blocks only Unix-socket resolvers and D-Bus,
  and DNS over IP stays reachable on the network. PostgreSQL and its
  backup and check units run with `PrivateNetwork=true` and
  `IPAddressDeny=any`, except when `backup.type = "s3"`. In that case
  (below), the resolver sockets are unmasked for endpoint DNS, while
  `-/run/dbus` stays masked.
- Importing `nixosModules.default` with zero services enabled leaves the
  host's `tmpfiles` and `nscd` untouched.
- Logs go only to the journal, at `logLevel` (default `info`). A failed
  get, put or list appears only from `debug`. A failed delete appears
  only from `trace`.
- A cluster the module creates has 1 MiB WAL segments, set by initdb's
  `--wal-segsize=1`. An `archiveTimeout` switch writes out the rest of
  the current segment on the cluster's disk, so a switch writes up to
  1 MiB rather than 16 (Evidence).
- With `backup.enable` (default off), PostgreSQL archives every WAL
  segment through pgBackRest, zstd-compressed, according to
  `backup.type`:
  - `"posix"` (default) archives to `backup.directory`, which is required
    for this type and must be `null` for `"s3"`. The directory is 0700
    and owned by `vss-<network>-postgresql`. pgBackRest writes 0640 files
    and 0750 directories inside it. `backup.s3` must be `null`.
  - `"s3"` archives to an S3-compatible bucket over TLS, configured by
    `backup.s3`:
    - `bucket`
    - `endpoint`: `host[:port]` or `https://host[:port]`, with no URL path
      and no scheme other than HTTPS
    - `region`
    - `path`: default `"/"`, with no `//` and no trailing slash
    - `uriStyle`: default `"host"`, which fails evaluation with an IP
      endpoint or a dotted bucket name. Use `"path"` for those.
    - `keyFile`
    - `secretKeyFile`
    - `caCertFile`: optional and public, readable by
      `vss-<network>-postgresql`, for example with mode `0644`

    TLS verification stays enabled, and no option disables it.
    `backup.directory` must be `null` and `backup.encryption.enable` must
    be `true`. So that pgBackRest can reach the S3 endpoint, PostgreSQL
    and its backup and check units drop `PrivateNetwork` and
    `IPAddressDeny`, unmask the resolver sockets while keeping
    `-/run/dbus` masked, and allow `AF_UNIX`, `AF_INET` and `AF_INET6`.
    The backup and check jobs also set `Wants` and `After` on
    `network-online.target`. PostgreSQL still passes
    `-c listen_addresses=` and `--auth-host=reject`, so it listens on a
    Unix socket only.

  A segment with writes is closed and archived after
  `backup.archiveTimeout` seconds (default 60). The repository therefore
  trails the cluster by at most that long, from the moment PostgreSQL
  starts, because the module runs a `CHECKPOINT` after each start.
- Every backup configuration (plaintext POSIX, encrypted POSIX, and S3)
  sets `cmd=` in `pgbackrest.conf` to
  `pgbackrest-vss-<network>-postgresql-cmd`. `restore_command` then runs
  that shim, either under `vss-<network>-postgresql.service` or directly
  outside systemd. For `archive-get`, the shim passes through exit `0`
  and `1` (absent WAL). It maps any other error to exit `255`, so
  PostgreSQL aborts recovery instead of promoting a rolled-back store.
- With `backup.encryption.enable` (default `false`, required for
  `type = "s3"`), pgBackRest encrypts backups and archived WAL on the
  client side with `repo1-cipher-type=aes-256-cbc`. `passphraseFile` is
  required when encryption is enabled and must be `null` when it is
  disabled. `passphraseFile`, `keyFile`, `secretKeyFile` and `caCertFile`
  must be absolute paths outside `/nix/store` and without `%`, so that
  `LoadCredential=` expands no specifier.
- When encryption or S3 is enabled, `vss-<network>-postgresql`,
  `-backup` and `-backup-check` receive secrets through systemd's
  `LoadCredential=`. Under systemd,
  `pgbackrest-vss-<network>-postgresql-cmd` loads
  `$CREDENTIALS_DIRECTORY` into `PGBACKREST_REPO1_*`. It exits `255` if
  any credential file is missing, unreadable or empty. Outside systemd,
  it keeps the inherited `PGBACKREST_REPO1_*`. Local pgBackRest workers
  run the real binary (`cfgBin()`) directly and inherit
  `PGBACKREST_REPO1_*` from `runuser`.
- `vss-<network>-postgresql-backup.service` runs on `backup.schedule`
  (default daily). A run missed while the host was off starts at boot.
  The service takes a full backup and keeps the newest `backup.retention`
  (default 7) backups and the WAL back to the oldest of them. It then
  verifies the repository, and it fails if pgBackRest reports any damage.
- `vss-<network>-postgresql-backup-check.service` runs a minute after it
  is activated, then hourly. It takes a full backup if the repository has
  none, forces a WAL switch and waits for that segment to arrive. It
  fails unless pgBackRest's status is ok.
- Neither job starts PostgreSQL. While PostgreSQL is stopped, as during a
  restore, both jobs fail. They never run at once, because one waits for
  the other.
- For `type = "posix"`, PostgreSQL starts even without a mount that holds
  `backup.directory`, but at boot it orders itself after that mount. This
  ordering comes from systemd's documentation, and the VM test breaks the
  mount at runtime only. The backup and the check require the mount and
  fail without it.
- `psql-vss-<network>` runs `psql` on the cluster's socket and the
  database `vss_<network>`, with the pager off. When root runs it, it
  clears the environment except `HOME=/var/empty` and `TERM`, and runs as
  `vss-<network>`. `TERM` is `dumb` if it is unset or holds anything but
  letters, digits and `._+-`. When any other user runs it, it runs as
  that caller, whom peer auth must admit. `vss-<network>` owns
  `vss_<network>`, so the session reads and writes every client's store.
- `pgbackrest-vss-<network>-postgresql` runs pgBackRest with this
  cluster's config and stanza. Root may run it, and it then runs
  pgBackRest as `vss-<network>-postgresql`, never as root.
  - For plaintext POSIX, root's environment is cleared except
    `HOME=/var/empty`. Any other caller runs pgBackRest as themselves.
  - When encryption or S3 is enabled, running it outside systemd requires
    root. Root first clears every exported environment variable in bash,
    setting only `HOME=/var/empty` and `PATH`, even if
    `CREDENTIALS_DIRECTORY` or `PGBACKREST_*` is inherited. It then reads
    the secret files in bash and hands them to
    `runuser --preserve-environment`. No secret appears in `argv`, and
    pgBackRest never runs as root.
- For `type = "posix"`, evaluation fails if `backup.directory` has a `.`
  or `..` component, or overlaps any of these:
  - `/tmp`, `/var/tmp` or `/run`
  - the state or blocks directory of any service this flake runs on the
    host, including `/var/lib/private/*` for `DynamicUser` units and
    `ldk-server-<network>-rpc-password` when it is auto-generated
  - another cluster's backup directory
- With backups off, the units are the same as those of a module that has
  no backup option.

## Boundaries

The module owns vss-server, its PostgreSQL instance and the firewall rule
for its port. It does not own:
- Admission. Signature auth isolates storage by key but lets any key
  create storage. The named interfaces are therefore the gatekeeper, and
  the host decides what reaches them.
- TLS, rate limiting, and authentication beyond signatures.
- Two hosts that share the same S3 bucket, `path` and stanza name. Each
  cluster requires its own bucket or `path` prefix.
- Keeping or recovering a repository cipher passphrase. Losing
  `passphraseFile` makes all encrypted backups unrecoverable. Switching
  an existing plaintext repository to encrypted requires a fresh
  repository and stanza.
- Anything beyond `backup.directory` for `type = "posix"`. The host ships
  the repository off-site with a tool of its choice, which reads as root
  or as `vss-<network>-postgresql`. The disk under the directory is the
  host's.
  - The host declares the disk's mount as a systemd mount unit
    (`fileSystems`) with `nofail`. Without the unit, the jobs' mount
    requirement binds only to the root mount. Without `nofail`, a missing
    disk stops the boot at `local-fs.target`.
  - `x-systemd.device-timeout` bounds how long PostgreSQL waits for a
    dead disk at boot.
  - The tool's interval bounds the off-site loss. A copy restores the
    newest backup it holds whole, with the WAL it holds (inferred,
    Evidence). The tool therefore skips `*.pgbackrest.tmp` files and does
    not run across the backup's schedule.
- Upgrading a cluster to a new PostgreSQL major version.
- Converting a cluster made with other WAL segments. Run `pg_resetwal
  --wal-segsize=1` on the cleanly stopped cluster, then make a fresh
  repository. The old repository's WAL has the old size, and the change
  can reuse the names of archived segments (Evidence).

While `firewall.managed` is on (default `true`), the module checks
`networking.firewall.enable`. It does not check that a firewall started
or what else the host opens in it. A port allowed on every interface, or
a trusted interface, admits vss-server's port too. Setting
`firewall.managed = false` skips that check and leaves all filtering to
the host, unverified. The module assumes that the client encrypts values
and obfuscates keys, as ldk-node does, since the server stores what it is
sent.

## Failure modes

- PostgreSQL exits or crashes. It restarts, although an explicit
  `systemctl stop` leaves it down. vss-server keeps running and
  reconnects on its next request. Requests in between fail, and the
  client sees the error.
- PostgreSQL cannot start because of a permanent fault, such as the
  version guard. After five starts in a window of five full
  start-and-stop cycles, the unit is failed and shows in
  `systemctl --failed`. vss-server gives up after five starts in a
  minute.
- The cluster is lost without backups. Every node's state in it is lost,
  and a node that restores from VSS sees an empty store. On mutinynet
  that costs test coins. On mainnet it would cost channel state.
- The cluster is lost with backups. The restore below brings back every
  write up to the last archived segment. Later writes are lost: up to
  `archiveTimeout` worth, plus the segment still open if `pg_wal` went
  with the cluster.
- A restore costs a client that wrote after the restore point more than
  those writes (inferred from rust-lightning, Evidence). Its stored
  ChannelManager is normally behind its monitors, so at startup LDK
  force-closes and broadcasts the monitor's newest commitment. The client
  has since revoked that commitment, and BOLT 5 lets the peer take the
  channel. Otherwise the client refuses to start or aborts at reconnect.
  Such a client must not start against the restored store. It recovers by
  LDK's procedure: start with an empty ChannelManager and no monitors,
  after the peer force-closes. A client cannot detect the rollback
  itself, because ldk-node writes every key unconditionally.
- A backup secret file (`passphraseFile`, `keyFile` or `secretKeyFile`)
  is missing. Unlike an unmounted POSIX backup disk, this makes systemd's
  `LoadCredential=` fail `vss-<network>-postgresql.service` (and its
  backup and check jobs) at `ExecStartPre` with
  `status=243/CREDENTIALS`.
- The archive or S3 fails during `archive-get` recovery replay, or a
  credential file in `pgbackrest-vss-<network>-postgresql-cmd` is
  missing, unreadable or empty. The shim maps any exit other than `0` or
  `1` to `255`. PostgreSQL then aborts recovery with `FATAL` and keeps
  `recovery.signal`, instead of treating the error as absent WAL and
  promoting a stale store. Each failed recovery start counts toward
  PostgreSQL's `startLimitBurst = 5`. An S3 outage that exhausts the
  burst therefore leaves the unit failed, even after S3 returns, until
  `systemctl reset-failed`.
- Switching an existing plaintext repository to encrypted fails loudly in
  pgBackRest (exit `95`, `CryptoError`). Create a fresh repository and
  stanza instead.
- Restore:
  1. Run `systemctl stop vss-server-<network> vss-<network>-postgresql`.
  2. If the damaged `/var/lib/vss-<network>-postgresql/<major>` is still
     there, move it aside.
  3. As root, run `pgbackrest-vss-<network>-postgresql restore`. It takes
     the newest backup and replays every archived segment.
  4. Run `systemctl start vss-<network>-postgresql`, then
     `vss-<network>-postgresql-backup`, because the restored cluster
     starts a new timeline.
  5. Start `vss-server-<network>` only after every client that wrote after
     the restore point has been told not to start its node.
- Migrating from the legacy singleton (`vss-server` and `vss-postgresql`
  at `/var/lib/vss-postgresql`) to `services.lsp.vss-server.<net>` without
  serving an empty store:
  1. Stop `vss-server.service`. Do not restart it on the old cluster.
  2. While `vss-postgresql.service` is still running, dump with peer auth
     (mode `0600`) using the running unit's PostgreSQL binary. Confirm
     that `pg_dump` exits 0 before you continue, because a truncated dump
     can still load cleanly:
     `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-postgresql)/exe")")`
     `(umask 077; runuser -u vss-postgresql -- "$PG_BIN/pg_dump" --host=/run/vss-postgresql --dbname=vss --no-owner --no-privileges > /root/vss-migration.sql)`
  3. Stop `vss-postgresql.service`. Leave `/var/lib/vss-postgresql` in
     place through step 4, so that the orphan guard prevents
     initialization of an empty cluster.
  4. Change the NixOS config from `services.lsp.vss-server` to
     `services.lsp.vss-server.<net>`. Carry over `port`, `bindAddress` and
     `firewall`. Only `mainnet` keeps port `8080`: `regtest` defaults to
     `18080`, `mutinynet` to `38080`, `testnet4` to `48080`, and `signet`
     to `58080`. Set a fresh `backup.directory`, so that the old backup
     repository stays untouched until the first new backup completes. Run
     `nixos-rebuild switch`. Expect a non-zero exit, because the orphan
     guard intentionally fails `vss-<net>-postgresql.service`, so
     `vss-server-<net>.service` never binds or serves an empty store.
  5. Stop `vss-server-<net>.service` and `vss-<net>-postgresql.service`.
     Move `/var/lib/vss-postgresql` aside
     (`mv /var/lib/vss-postgresql /root/vss-postgresql.pre-network.bak`).
     Reset the start-limit counters on both units
     (`systemctl reset-failed vss-<net>-postgresql.service vss-server-<net>.service`).
     Start `vss-<net>-postgresql.service`.
  6. Restore atomically as `vss-<net>` through peer auth, before
     `vss-server-<net>` creates `vss_db`:
     `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-<net>-postgresql)/exe")")`
     `runuser -u vss-<net> -- "$PG_BIN/psql" --host=/run/vss-<net>-postgresql --dbname=vss_<net> --single-transaction --set=ON_ERROR_STOP=1 < /root/vss-migration.sql`
  7. Only after step 6 exits 0, start `vss-server-<net>.service` and
     verify reads. Then run
     `systemctl start vss-<net>-postgresql-backup-check.service` to
     confirm that the first full backup completes before you retire old
     backups. Do not wait for the hourly timer if its boot run already
     failed in step 4.

  Do not reboot or run `nixos-rebuild` anywhere between steps 1 and 7.
  The recovery steps below are inferred and untested.
  - Between steps 1 and 4, the boot generation still enables the legacy
    `vss-server.service`. If it starts at any point after step 2's dump,
    clients may write newer rows. Stop `vss-server.service` and repeat
    from step 2 before you continue.
  - Between steps 5 and 7, `/var/lib/vss-postgresql` is moved aside and
    the new cluster initializes. A reboot or rebuild before step 6
    finishes then auto-starts `vss-server-<net>.service` on an empty
    database, and it may let the backup check tie the fresh
    `backup.directory` to the empty cluster's system identifier. If that
    happens:
    - Stop `vss-server-<net>.service`, `vss-<net>-postgresql.service`, and
      both backup timers and jobs
      (`vss-<net>-postgresql-backup.{timer,service}` and
      `vss-<net>-postgresql-backup-check.{timer,service}`).
    - Remove the empty `/var/lib/vss-<net>-postgresql`.
    - Move the contents of the new `backup.directory` aside, never the
      legacy repository.
    - Resume at step 5's `reset-failed`, skipping the `mv` that is already
      done.
  - If step 4 enables multiple networks that had clients on the singleton,
    first stop every enabled `vss-server-<net>.service` and
    `vss-<net>-postgresql.service`. Move `/var/lib/vss-postgresql` aside
    once. Then run step 5's `reset-failed` and start, and step 6, for
    every such network before you start their `vss-server-<net>.service`
    units in step 7.
- Archiving fails because the directory is unwritable or missing, or its
  disk is full. PostgreSQL keeps the segments in `pg_wal` and retries, VSS
  keeps serving, and the check fails within the hour. `pg_wal` grows on
  the cluster's disk until archiving resumes.
- The repository's disk is not mounted. PostgreSQL starts and VSS serves.
  Archiving fails and leaves at most an empty directory on the disk
  beneath, since only the jobs, which require the mount, create a
  repository. Running
  `pgbackrest-vss-<network>-postgresql stanza-create` by hand meanwhile
  would make one there. The check fails on its next run, within the hour,
  with "Dependency failed". Once the disk is mounted, archiving catches up
  without a restart. Until PostgreSQL restarts, though, the whole
  remounted disk is writable to it wherever file modes allow, because the
  mount reaches its namespace read-write.
- `package` declares `signatureAuth` but lacks `sigs`. With no JWT key,
  vss-server exits at start with "No authentication method configured",
  and systemd gives up after five starts in a minute. If the package is
  built with `--cfg noop_authorizer`, it serves without auth instead. Both
  outcomes are inferred from source (Evidence) and untested.
- The repository is damaged. The backup unit fails after its backup, with
  pgBackRest's report (`status: error`) or error in its journal.

## Constraints

- Plain HTTP on a LAN is fit for mutinynet only. The server sees
  ciphertext, its sizes, timing, the store id, the client's public key and
  obfuscated keys, so it sees which keys change and how often.
- The signature-auth header signs a constant, the public key and a
  timestamp, not the request. It passes for 24 hours either side of now.
  Over plain HTTP, anyone who sees one request can replay its header for a
  day to read the store's ciphertext, list its keys, and overwrite or
  delete its objects. Encryption stops them from forging readable state,
  not from destroying it. TLS closes this to the network but not to
  whoever terminates the TLS.
- At `debug`, vss-server, through tokio-postgres, logs each statement with
  its parameters, so the journal holds a second copy of the store.

## Evidence

Read 2026-11-23 unless stated, with vss-server at 406370659b56.
- ldk-node's `build_with_vss_store` takes fixed headers and builds the
  store with signature auth. See ldk-node 349779e (amackillop/ldk-node)
  src/builder.rs:860-866.
- vss-server verifies JWTs, but "operators must provide their own token
  issuance service" (README.md:104).
- Signature auth "**must** be paired with a network-level gatekeeper"
  (README.md:109).
- The signature covers `SIGNING_CONSTANT`, the public key and the time
  string, and the time must be within 24 hours of now
  (auth-impls/src/signature.rs:58-84).
- The paths `/vss`, `/metrics`, the four API paths and the 400 for any
  other are at server/src/vss_service.rs:68,82,93-139.
- The default features are `jwt`, `sigs` and `postgres-native-tls`
  (server/Cargo.toml:13).
- The authorizer, read 2026-12-13:
  - With `jwt`, it uses JWT only when `rsa_pem` is set. Otherwise it uses
    signatures with `sigs`, and otherwise it exits with "No authentication
    method configured" (server/src/main.rs:92-131).
  - `rsa_pem` comes from `VSS_JWT_RSA_PEM` or the config file
    (server/src/util/config.rs:10,163-166). The file is read only when its
    path is the first argument (server/src/main.rs:40-45).
  - Under `--cfg noop_authorizer`, with no authorizer configured, it
    serves through `NoopAuthorizer` and warns "No authentication method
    configured, all storage with the same store id will be commingled."
    (server/src/main.rs:119-125). This is reached only while no JWT
    authorizer is set and no `sigs` build has set signatures (:111-117).
  - Upstream's docs build that mode,
    `RUSTFLAGS="--cfg noop_authorizer" cargo run --no-default-features`,
    and say "Do not expose this mode outside a local test environment"
    (docs/getting-started.md:122-125). Its CI workflows build it too
    (.github/workflows/server-tests.yml:50).
  - NixOS merges `systemd.globalEnvironment` into each unit's environment
    and writes only its non-null values
    (nixos/lib/systemd-lib.nix:792-797, nixpkgs 3457b69a).
- The DSN is `postgresql://user:password@address/db`, and the password is
  mandatory (server/src/util/config.rs:199,214). tokio-postgres 0.7.16
  reads a percent-encoded socket directory as the URL host
  (src/config.rs:198).
- Console logs go to stdout and stderr besides the file
  (server/src/util/logger.rs:93-115). One level applies to every crate
  (:63,83-84).
- Request failures are logged at `debug` for get, put and list, and at
  `trace` for delete (server/src/vss_service.rs:152,168,197,183).
- Statement parameters are logged at `debug` by tokio-postgres 0.7.16
  (src/query.rs:20-30,45).
- vss-server reconnects a dead connection before a query
  (impls/src/postgres_store.rs:122). `tests/vss-server-lan.nix` kills
  PostgreSQL, sees a request fail with 500 while it is down, then reads
  the value back once systemd has restarted it, under the same vss-server
  PID.
- ldk-node derives a data encryption key and a key obfuscator from the
  seed. See ldk-node 349779e (amackillop/ldk-node)
  src/io/vss_store.rs:106-108.
- nixpkgs' PostgreSQL unit always restarts under a start limit
  (nixos/modules/services/databases/postgresql.nix:802,866-867) and names
  data directories by `psqlSchema`
  (pkgs/servers/sql/postgresql/generic.nix:557), nixpkgs 3457b69a.
- NixOS's firewall rules, `networking.firewall.interfaces` among them,
  apply only under `networking.firewall.enable`, on each backend
  (nixos/modules/services/networking/firewall-iptables.nix:322,
  firewall-nftables.nix:62, firewall-firewalld.nix:7). The firewalld
  daemon runs under `services.firewalld.enable` alone
  (firewalld/default.nix:42,57). The firewalld backend refuses
  `networking.firewall.interfaces` (firewall-firewalld.nix:8-15). Read
  2026-11-24, nixpkgs 3457b69a.
- Inferred from those: while `firewall.managed` is on (default), a
  firewalld host with `networking.firewall.enable` on can bind vss-server
  beyond loopback but cannot name interfaces. With
  `networking.firewall.enable` off, `firewall.interfaces` would reach no
  backend. Setting `firewall.managed = false` opts out when an external
  firewall filters the port.
- Under `PrivateDevices=true` with `ProtectSystem=strict`, a unit still
  writes the host's world-writable `/dev/shm` and `/dev/mqueue`. A VM unit
  under `nix/hardening.nix` without its `ReadOnlyPaths` created files
  there that the host listed while the unit ran (2026-11-25, systemd 260,
  nixpkgs 3457b69a). `RemoveIPC` deletes them only once the unit stops.
  bitcoinix/bitcoinix da2a8ae2 pkgs/lib.nix makes `/dev` read-only for the
  same reason.
- `PrivateIPC=` gives a unit "its own set of System V IPC identifiers and
  its own POSIX message queue file system" (systemd.exec(5), systemd 260).
- With `/dev/shm` read-only, PostgreSQL 18 set to
  `dynamic_shared_memory_type = posix` stops at start with "could not open
  shared memory segment ... Read-only file system", and initdb picks
  `sysv` itself (VM runs, 2026-11-25). A cluster initialized while
  `/dev/shm` was writable may hold `posix`. `tests/vss-server.nix` writes
  `posix` into `postgresql.conf` and sees the server start with `sysv`.
- Under DynamicUser, initdb failed on first boot ("could not look up
  effective user ID ... user does not exist"). This was the module's first
  VM test run, 2026-11-22, recorded in its commit message. No test
  reproduces it.

Backups, read 2026-12-04 unless stated. ldk-node 179b4b26 and
rust-lightning d7a98064 are the revisions that lightningdevkit/ldk-server
ceb326f4 locks. pgBackRest 2.58.0 is nixpkgs 3457b69a's
(pkgs/by-name/pg/pgbackrest/package.nix:23), read in its source.
- ldk-node writes every key with version -1 and no global version
  (src/io/vss_store.rs:568,576, deletes :614). Reads drop the stored
  version (:551). vss-server resets a key's version to 1 on each such
  write (impls/src/postgres_store.rs:397,470-476). The protocol leaves
  global versioning to clients that store it (api/src/proto/vss.proto:50-67).
- For a ChannelManager that is stale against its monitor: "The channel
  will be force-closed and the latest commitment transaction from the
  ChannelMonitor broadcast" (lightning/src/ln/channelmanager.rs:19619-19647),
  carried out by chain/channelmonitor.rs:4365-4378. A monitor that is stale
  against the manager fails the read with `DangerousValue`
  (channelmanager.rs:19991-20006). Proof at reconnect that the node is
  behind panics before any broadcast (ln/channel.rs:10825-10838).
- Inferred from those: monitors persist before each message and the
  manager persists lazily, so a store restored to before a client's last
  channel update holds a monitor whose newest commitment the client has
  revoked.
- BOLT 5, "Revoked Transaction Close Handling": "the other node in the
  channel can use its revocation private key to claim all the funds from
  the channel's original funding transaction". "Failing a Channel",
  Requirements: "if the node knows or assumes its channel state is
  outdated: MUST NOT broadcast its *last commitment transaction*."
  (lightning/bolts 191462825ae3).
- `archive_timeout`: "archived files that are closed early due to a forced
  switch are still the same length as completely full files ... settings
  of a minute or so are usually reasonable" (PostgreSQL 18 docs, 19.5.3
  Archiving). A switched segment's remainder is zeroed for compressibility
  (src/backend/access/transam/xlog.c:1324-1349, PostgreSQL 18.7). An
  all-zero 16 MiB segment is 541 bytes under zstd level 3 (measured).
- `archive_timeout` forces no switch until the checkpointer first wakes
  after a start. With writes every 5 s and no checkpoint, PostgreSQL 18.7
  (and 17) switched no segment in three minutes, then every 10 s once a
  `CHECKPOINT` ran, and first at 30 s under `checkpoint_timeout = 30` (run
  locally). In the VM, no switch came in the 46 s after boot. Inferred: the
  checkpointer's first sleep is sized while recovery is still in progress,
  when the archive timeout is skipped
  (src/backend/postmaster/checkpointer.c:571-582), so it lasts
  `checkpoint_timeout`, five minutes by default.
- pgBackRest sets its umask to 0000 and writes repository files 0640 and
  directories 0750 (`neutral-umask`, default on,
  src/build/config/config.yaml:852-855, src/build/help/help.xml:320). The
  VM test reads those modes.
- pgBackRest connects by libpq to `pg1-socket-path` (src/db/helper.c:35).
  `archive-push` takes no lock (src/build/config/config.yaml,
  `archive-push`). Repository files are written to `*.pgbackrest.tmp`,
  synced and renamed (src/storage/posix/write.c:200-225), and a backup's
  manifest is written last (src/command/backup/backup.c:2463-2470).
- pgBackRest's `verify` writes its report only under `--output=text` (the
  default is `none`, src/build/config/config.yaml, `output`), only when it
  counts damage, and exits 0 either way
  (src/command/verify/verify.c:1853-1886). A backup file with a wrong
  checksum gave `status: error` and exit 0 (run locally). A WAL segment it
  cannot parse is an error exit instead. `restore` creates a missing data
  directory (src/command/restore/restore.c:1167).
- `tests/vss-server-backup.nix`, 2026-12-04:
  - The check's first run takes the first backup.
  - A write after it reaches the repository in about 10 s with
    `archiveTimeout = 10`, unforced.
  - With PostgreSQL stopped, the backup unit fails and PostgreSQL stays
    stopped.
  - After the cluster is deleted and restored, vss-server returns both
    writes.
  - A backup file with a wrong checksum fails the backup unit with
    `status: error`, and an unparsable WAL segment fails it with
    `ERROR: [029]`.
  - After a restart of PostgreSQL, a write reaches the repository within
    60 s. A run with the module's `CHECKPOINT` removed timed out there.
  - The backup and the check started together both finish. A run with the
    module's lock removed failed the check with `ERROR: [050]: unable to
    acquire lock`, since pgBackRest's own locks do not wait
    (src/common/lock.c:198, `LOCK_NB`).
- `tests/vss-server-backup.nix` keeps the repository on a second disk. With
  that disk's mount broken, PostgreSQL and vss-server start, a write is
  accepted, PostgreSQL logs "archive command failed", no file appears under
  the mount point, and the check fails with "Dependency failed". Once the
  disk is mounted again, the write's segment reaches the repository under
  the same PostgreSQL process, whose mount namespace then shows the disk at
  the mount point read-write over the old bind (2026-12-04).
- `WantsMountsFor=` is `RequiresMountsFor=` with `Wants=` in place of
  `Requires=` (systemd.unit(5), systemd 260.5,
  man/systemd.unit.xml:950-956).
- The maintainer's desktop, 2026-12-05, 16 h after archiving began:
  - 948 segments were archived in 956 minutes, so `archiveTimeout`
    switched one nearly every minute.
  - The repository was 753M. The two full backups in it are 9.4 and 10 MB,
    so WAL came to about 1.1 GB a day after zst.
  - The cluster was 37.9 MB and the `vss` database 15 MB.
  - `pg_stat_wal` showed 4,859 MB in 11 days 21 h since initdb, and
    257,084 full-page images among 6.2M records.
  - The WAL position moved 251,658,368 bytes (15 segments) in 15 minutes.
    Each switch skips to the segment's end, so the position advances 16 MiB
    a minute whatever was written.
- The same host, 2026-12-05: a restore of the newest full backup into a
  scratch directory took 12.6 s, and replaying its 14 h of WAL (about 860
  segments) took 50 s. The restored `vss_db` matched the live one on its
  164 rows and largest `sort_order`, and its newest `last_updated_at` was
  60 s behind the live one. `pg_ctl -w` returns once recovery starts,
  before replay ends, even with `hot_standby` off.
- The same host, 2026-12-05, over five minutes (`pg_stat_user_tables`,
  `vss_db`): 6 to 9 small updates a minute, and in four of the minutes one
  733,568-byte value rewritten (368 TOAST chunks inserted and 368
  deleted). At that rate this is about 0.85 GB a day, most of the 1.1 GB of
  WAL archived a day. ldk-node rewrites its BDK wallet's whole merged
  `tx_graph` under one key whenever a persist's change set touches it
  (src/wallet/persist.rs:180-183), and syncs the on-chain wallet every 80 s
  by default (src/config.rs:28). Inferred: the value is one client's
  `tx_graph`, rewritten on each sync. Its ciphertext does not compress.
- Inferred from those: a copy of the repository taken at any moment
  restores its newest whole backup with the WAL it holds. pgBackRest's
  documentation does not discuss copying a live repository.
- The maintainer's desktop, 2026-12-05, 19 h after archiving began, with 16
  MiB segments: `pg_stat_io` counted 25.12 GB of WAL writes in context
  `normal` since initdb, 0.15 GB in `init` (checkpoints recycle segments),
  and 3.10 GB of relation writes. `pg_stat_wal` had counted 4.9 GB of WAL
  records 3 h before (above). Inferred: most of the difference is the
  switches, one a minute, each writing out up to 16 MiB. That is up to
  24 GB a day on the cluster's disk at the default `archiveTimeout`,
  whatever the clients write.
- Run locally, 2026-12-06, PostgreSQL 18.7: one 1 kB update every 5 s for
  120 s under `archive_timeout = 10`. `pg_stat_io` counted 193.3 MB of WAL
  writes in context `normal` with 16 MiB segments and 12.9 MB with
  `--wal-segsize=1`, for 12 and 13 segments archived. A switched segment
  holding one update was about 700 bytes under zstd level 3 at 16 MiB and
  about 200 at 1 MiB.
- Run locally, 2026-12-06: a 16 MiB cluster was stopped cleanly, then
  `pg_resetwal --wal-segsize=1` ran on it. It started with 1 MiB segments
  and its rows intact, at segment `...60` where it had stopped in `...03`.
- initdb's `--wal-segsize` defaults to 16 MB, takes a power of 2 from 1 to
  1024, and "may be useful to adjust ... to control the granularity of WAL
  log shipping or archiving". `pg_resetwal --wal-segsize` changes it on an
  existing cluster, but "some segment size changes can cause previous WAL
  file names to be reused" (initdb(1), pg_resetwal(1), PostgreSQL 18.7).
- `tests/vss-server-backup.nix`, 2026-12-06: an archived segment
  decompresses to 1,048,576 bytes.
- Read 2026-12-25 on systemd 262.2:
  - `systemd.exec(5)` documents `ProtectSystem=strict` as mounting the
    hierarchy read-only except `/dev`, `/proc` and `/sys`. So `/run` is
    already read-only, and listing it in `ReadOnlyPaths` is explicit
    (matching `bitcoinix`), while widening `ReadOnlyPaths` to `/dev` closes
    `/dev/hugepages`.
  - `tmpfiles.d(5)` `:` prefixes on mode, user and group create missing
    directories without resetting existing ownership.
  - In `src/core/namespace.c:1072-1081,2228-2230,2490-2496,2961-2971`,
    `ReadOnlyPaths=/dev` merges with `MOUNT_PRIVATE_DEV` and recursively
    remounts `/dev`, `/dev/shm` and `/dev/hugepages`. `PrivateIPC=true`
    adds a separate `MOUNT_MQUEUEFS` entry at `/dev/mqueue` that sits in
    `deny_list` and stays writable unless `/dev/mqueue` is also listed in
    `ReadOnlyPaths`.
  - `tests/vss-server.nix` (with `services.resolved.enable = true`)
    verifies `LimitCORE == 0`, read-only `/run`, `/dev/shm`, `/dev/mqueue`
    and `/dev/hugepages` (when present), mode `0` and empty listings for
    `/run/nscd`, `/run/systemd/resolve` and `/run/dbus` inside
    `nsenter -t <pid> -m`, `Permission denied` for
    `runuser -u vss-regtest -- ls /run/nscd`, and preserved
    `/run/systemd/resolve` ownership after `systemd-tmpfiles --create`. It
    waits for `nscd.service`, restarts `nscd` and `systemd-resolved`
    unconditionally, and verifies that the `/run/nscd` and
    `/run/systemd/resolve` masks survive `nscd`, `systemd-resolved` and
    `vss-server-regtest` restarts.
  - `checks/flake-assertions.nix` (updated 2026-12-25) checks
    `InaccessiblePaths` on `vss-server-mutinynet`,
    `vss-mutinynet-postgresql`, their `-backup` and `-backup-check` units,
    `vss-server-regtest`, `vss-regtest-postgresql`,
    `rgs-mutinynet-postgresql`, its `-backup` and `-backup-check` units,
    and `rgs-mutinynet-http`. It also checks that zero enabled services
    leave `tmpfiles` and `nscd` untouched.
  - The hardening patterns are adapted from `bitcoinix/bitcoinix`
    `85ad9aa4` (MIT).
- Read 2026-12-25, vss-server at 406370659b56:
  - `VSS_MAX_REQUEST_BODY_SIZE` is declared at
    `server/src/util/config.rs:6`.
  - `MAXIMUM_REQUEST_BODY_SIZE` is `1024 * 1024 * 1024` (1 GiB), validated
    and defaulted at `server/src/vss_service.rs:25,35-51`.
  - Request bodies are read under
    `Limited::new(body, maximum_request_body_size)` after auth and rejected
    with `StatusCode::PAYLOAD_TOO_LARGE` (`413`) and
    `"Request body too large"` at `server/src/vss_service.rs:219-233`.
  - `init_database` runs unquoted `format!("{} {};", INIT_DB_CMD, db_name)`
    (`CREATE DATABASE {db_name};`) at `impls/src/postgres_store.rs:191`, so
    database names use underscores (`vss_<network>`) rather than hyphens.
- `tests/vss-server.nix` (2026-12-25) verifies:
  - `vss-server-regtest` (`18080`, `vss_regtest`) and `vss-server-mainnet`
    (`8080`, `vss_mainnet`) coexist.
  - Authenticated `putObjects` over `1024` bytes returns HTTP `413` on
    `mainnet` and `200` on `regtest`.
  - The 7-step live-switch migration from `/var/lib/vss-postgresql/18` runs
    through a NixOS `specialisation`. Switching with
    `/var/lib/vss-postgresql` in place exits non-zero, leaves
    `/var/lib/vss-regtest-postgresql/18/PG_VERSION` and the fresh
    `/var/backups/vss-regtest` absent, leaves the legacy backup directory
    ownership untouched, and keeps port `8080` unbound.
  - Steps 5 to 7 restore the row, serve it from `vss-server-regtest` on
    port `8080`, pass `vss-regtest-postgresql-backup-check.service` with a
    valid full backup in `/var/backups/vss-regtest`, and leave the legacy
    backup directory owner and marker unchanged.
- `checks/address-tests.nix` (2026-12-25) pins `nix/address.nix` IPv4,
  IPv6, RFC 5952 canonicalization, loopback and wildcard detection, CIDR
  validation, and rejection of IPv4-mapped IPv6 (`::ffff:0:0/96`).
  `tests/ipv6-listeners.nix` (2026-12-25) verifies `vss-server-regtest` on
  `[::1]:18080`, and on `bindAddress = "::"` it observes a dual-stack
  socket (`*:18080`, accepting both `[::1]` and `127.0.0.1` under Linux's
  default `net.ipv6.bindv6only=0`).
- Read 2026-12-25, pgBackRest 2.58.0 source:
  - `repo1-s3-endpoint` parses host and port with HTTPS as the default
    protocol (`src/storage/s3/helper.c:34-38`), and TLS verification stays
    enabled with an optional `repo1-storage-ca-file`
    (`src/storage/s3/helper.c:119`).
  - `PGBACKREST_*` environment variables map directly to lowercase `-`
    config keys (`src/config/parse.c:1967-1987`), so the cipher passphrase
    and S3 keys need not appear in `pgbackrest.conf`.
  - Global `cmd` overrides the binary written to PostgreSQL's
    `restore_command` (`src/config/parse.auto.c.inc:1525-1543`,
    `src/command/restore/restore.c:1536-1540`). Local workers run
    `cfgBin()` directly (`src/protocol/helper.c:221`).
  - `repo-symlink` is a POSIX-only option
    (`src/config/parse.auto.c.inc:9860-9885`), though unresolved
    config-file options are ignored (`src/config/parse.c:2391-2395`).
    `repo1-path` rejects `//` (`src/config/parse.c:2625-2629`).
  - `archive-get` exits `1` when a segment is absent and with its error
    code on real failures such as `49` (`HostConnectError`), `95`
    (`CryptoError`) and `101` (`ServiceError`) (`src/command/exit.c:138`,
    `src/common/error/error.auto.c.inc:30,65,71`).
  - `src/info/info.c:233` hints `is or was the repo encrypted?` on
    `CryptoError` (`95`), and bad S3 credentials abort `restore` with
    `BackupSetInvalidError` (`75`) after
    `ProtocolError: HTTP request failed with 403` on `backup.info`.
  - PostgreSQL's `restore_command` aborts recovery only on a signal or a
    shell error (`runtime-config-wal.html`). `tests/vss-server-backup-s3.nix`
    verifies this for exit `255`.
- `tests/vss-server-assertions.nix` (2026-12-25) pins:
  - rejection of `/nix/store` and `%` paths for `passphraseFile`,
    `keyFile`, `secretKeyFile` and `caCertFile`
  - strict `s3.endpoint` and `s3.path` validation
  - rejection of `s3.uriStyle = "host"` with IP endpoints or dotted bucket
    names
  - all `backup.type`, `encryption`, `s3` and `directory` assertions
  - `network-online.target` ordering on S3 jobs only
  - `LoadCredential=` on all three units
  - POSIX against S3 network isolation, with PostgreSQL keeping
    `-c listen_addresses=`
  - `pgbackrest.conf` contents without secrets, and without
    `repo1-symlink` on S3
- `tests/vss-server-backup.nix` (2026-12-25, `encrypted` node) and
  `tests/vss-server-backup-s3.nix` (2026-12-25, local TLS `versitygw`
  v1.12.0 with `endpoint = "127.0.0.1:7070"`, `path = "/lsp-vss"`,
  `uriStyle = "path"`, and `0644` `caCertFile`). DNS resolution and
  `uriStyle = "host"` inside the relaxed sandbox are inferred rather than
  VM-tested. The tests verify:
  - full backup and post-backup row WAL archiving
  - restore under `strace -f -e trace=execve`, showing a `restore:local`
    worker with zero secrets in `argv`
  - WAL replay that reads both pre-backup and post-backup rows
  - `archive-get` errors during replay aborting recovery with exit `255`
    and `FATAL` and preserving `recovery.signal`. The cases are bad S3
    credentials during live recovery, and a stopped `versitygw` with
    `--io-timeout=1`, which yields `RepoInvalidError` `103` wrapping
    `HostConnectError` (`src/command/archive/get/get.c:501`), mapped to
    `255` in the shim
  - a wrong passphrase during `restore` exiting `75` (`FormatError`,
    `no backup set found to restore`)
  - a plaintext-to-encrypted `check` exiting `95` with
    `is or was the repo encrypted`
  - bad S3 credentials exiting `75` with `HTTP request failed with 403`
  - non-root refusal, and root ignoring an inherited
    `CREDENTIALS_DIRECTORY`
  - refusal of a missing or empty credential (`1` in the wrapper, `255` in
    the shim on `archive-get`)
  - a missing secret giving `status=243/CREDENTIALS` on `ExecStartPre` for
    all three units
  - a canary-tested scan that finds zero secrets across unit scripts,
    configs, unit files and the journal
  - `systemd-analyze security` with `--threshold=14` on all three S3 units
    and `--threshold=5` on both POSIX nodes
- `checks/flake-assertions.nix` (2026-12-25) pins that a POSIX
  `backup.directory` overlapping any of these fails evaluation with an
  assertion naming both paths: `bitcoind` (`dataDir` or `blocksDir`,
  including trailing slashes, `//`, `.` and `..` components, and `/`),
  `esplora`, `fulcrum`, `ldk-server` (and its auto-password generator state
  only when auto-generated), or `regtest-payer`. `type = "s3"` skips the
  POSIX overlap checks.
- Checked 2026-12-26: `tests/vss-server.nix` verifies `psql-vss-<network>`
  for root (ignoring inherited `PGUSER`, `PGDATABASE` and `HOME`) and for
  `vss-<network>`, table creation and insert through it, `nobody` refused
  with `role "nobody" does not exist`, and root's
  `pgbackrest-vss-regtest-postgresql check` passing peer auth with
  `PGBACKREST_REPO1_PATH` set in its environment.

## Open questions

- Whether to add a synchronous replica, which loses no committed write,
  before the store holds mainnet channel state. Any rollback costs the
  clients active in its window.
- Rollback detection in ldk-node: send and persist `global_version`, and
  compare it before reading channel state.
- Archived WAL grows with each client's wallet history times its sync rate,
  since ldk-node rewrites the whole `tx_graph` (Evidence). That is most of
  1.1 GB a day for one client's 733 KB. Writing only the change would be a
  client-side change.
- A patch could scope `logLevel` to vss-server's own crates, if the
  journal's size at `debug` becomes a problem.
