# Spec 01: VSS

## Motivation

The first caller is a Lightning node on ldk-node that keeps its durable state
in VSS through `Builder::build_with_vss_store`. That method speaks
vss-server's signature auth, and the node passes a fixed store id and no extra
headers. `nixosModules.vss-server` runs `lightningdevkit/vss-server` for the
node, on a host that the node reaches over the LAN.

Rejected:
- The host's `services.postgresql`. A host has one instance, so VSS would
  share its version, upgrades and roles with everything else the host runs.
- JWT auth. vss-server verifies tokens but issues none, so JWT needs an issuer
  that nobody runs yet.
- DynamicUser for either unit. On first boot, `initdb` could not resolve its
  own uid. PostgreSQL's peer auth resolves vss-server's uid to a name the same
  way, so it would fail too (inferred). See `git log --grep DynamicUser`.
- Nightly `pg_dump` for backups. It loses up to a day of writes, and a store
  restored to any earlier point can make a client broadcast a revoked
  commitment (see Failure modes).
- Archiving with PostgreSQL's own `archive_command` and `pg_basebackup`. This
  repository would then have to write and test the shell for durable copy,
  idempotent re-push, history files, retention and verification. pgBackRest
  already does each of these.
- nixpkgs' `services.pgbackrest`. It has one global config and is tied to
  `services.postgresql`.
- Unencrypted or default-on off-site shipping. Off-site storage stays opt-in
  (`backup.type = "s3"`). It requires TLS with verification always enabled and
  client-side AES-256-CBC encryption so that the storage provider never holds
  plaintext.

## Behaviour

- Options live under `services.lsp.vss-server.<network>` (defined in
  `nix/vss-server/module.nix`; backup options in `nix/postgresql.nix`) for a
  fixed set of networks:

  | Network | Default port |
  | --- | --- |
  | `mainnet` | `8080` |
  | `regtest` | `18080` |
  | `mutinynet` | `38080` |
  | `testnet4` | `48080` |
  | `signet` | `58080` |

  Default ports in `32768-60999` fall inside Linux's default
  `ip_local_port_range` (spec 07); reserve them in
  `net.ipv4.ip_local_reserved_ports` or override `port`.
- The top-level `services.vss-server` option is removed via
  `mkRemovedOptionModule`; setting it fails evaluation and points to
  `services.lsp.vss-server.<network>` and this spec's migration steps.
- `vss-server-<network>` listens on `bindAddress:port` (loopback by default).
  The API is under `/vss`; `/metrics` answers without auth. `/vss/getObject`,
  `/vss/putObjects`, `/vss/deleteObject` and `/vss/listKeyVersions` require a
  signature-auth header; any other path except `/metrics` answers `400`.
- `maxRequestBodySize` (`1`..`1073741824`, default `null`) sets
  `VSS_MAX_REQUEST_BODY_SIZE` when non-null and leaves it unset (upstream's
  1 GiB ceiling) when `null`. Bodies over the limit return HTTP `413` after
  auth (External evidence).
- `package` supplies `bin/vss-server`, defaulting to `packages.vss-server` (or
  a build from the host's `pkgs` when `services.lsp.useVersionLockedPkgs` is
  `false`). Runtime helpers (`postgresql_18`, `pgbackrest`, `coreutils`,
  `util-linux`, `jq`) always come from the host's `pkgs`.
- `package` must declare `passthru.lsp.signatureAuth` or evaluation fails
  naming `package`. The declaration asserts the build enables `sigs`: a build
  without `sigs` and no JWT key exits at start unless compiled with
  `--cfg noop_authorizer`, which serves every request unauthenticated and
  commingles storage by store id (External evidence). The module guarantees
  signature auth only as far as the declaration is true. The default package
  declares it and builds with `sigs` alone so no JWT key can switch its
  scheme.
- A build that also has `jwt` switches to JWT if `VSS_JWT_RSA_PEM` reaches it.
  For each enabled network, evaluation fails naming the route if
  `VSS_JWT_RSA_PEM` appears in `systemd.services.vss-server-<network>.environment`,
  `systemd.globalEnvironment` (unless masked by `null` in the unit),
  `systemd.settings.Manager.DefaultEnvironment`, or the unit's `Environment=`
  / `PassEnvironment=`; or if the unit sets `EnvironmentFile=` (contents
  opaque at eval time). Disabled networks are not inspected. No config file is
  passed. Evaluation cannot see runtime `systemctl set-environment`.
- The firewall admits `port` only on `firewall.interfaces`. `bindAddress`
  accepts IPv4 and non-link-local IPv6, excluding IPv4-mapped IPv6
  (`::ffff:0:0/96`) and unscoped link-local (`fe80::/10`) (`nix/address.nix`,
  spec 02 External evidence). Naming interfaces on loopback fails evaluation.
- `firewall.managed` defaults to `true`: non-loopback `bindAddress` fails
  evaluation if `networking.firewall.enable` is off (even with firewalld
  alone). `firewall.managed = false` opts out for an external firewall and
  forbids `firewall.interfaces`.
- `vss-<network>-postgresql.service` has no TCP listener, a private network
  namespace (except under `backup.type = "s3"`), and a `pg_hba` using peer
  auth on its Unix socket while rejecting TCP.
- `vss-server-<network>` runs as user and group `vss-<network>` and connects
  via `/run/vss-<network>-postgresql` as role `vss-<network>`, which owns
  database `vss_<network>` (underscore because upstream runs unquoted
  `CREATE DATABASE {db_name};`). Each start creates the role and database if
  missing.
- PostgreSQL dynamic shared memory is forced to `sysv` on the command line,
  overriding `postgresql.conf`.
- A cluster lives in `/var/lib/vss-<network>-postgresql/<major>`. If that
  directory holds no cluster and a sibling directory beside it does,
  PostgreSQL refuses to start.
- Legacy singleton orphan guard: before `makeRepo` and `initdb`, a privileged
  `+` `ExecStartPre` with `HOME=/var/empty` checks whether
  `/var/lib/vss-<network>-postgresql/<major>/PG_VERSION` is absent while some
  `/var/lib/vss-postgresql/*/PG_VERSION` exists. If both hold, PostgreSQL
  exits `1` naming `/var/lib/vss-postgresql` and `specs/01-vss.md`, neither
  chowning a backup directory nor initialising an empty cluster.
  `vss-server-<network>` keeps `wants` and `after` on its PostgreSQL unit, so
  while PostgreSQL fails it cannot connect or bind its TCP listener.
- Inside either unit, `/run` (outside the unit's own `RuntimeDirectory` and
  declared `ReadWritePaths`) and `/dev` (including `/dev/shm`, `/dev/mqueue`
  and `/dev/hugepages`) are read-only, core dumps are off (`LimitCORE=0`), and
  System V IPC and message queues use a private IPC namespace. Privileged `+`
  `ExecStartPre` commands (`check-legacy`, `makeRepo`) run with
  `HOME=/var/empty`.
- While any `vss-server.<network>` or `rgs.<network>` is enabled,
  `nix/resolver-mask.nix` masks `/run/nscd`, `/run/systemd/resolve`,
  `/run/dbus`, and (when `services.avahi.enable`) `/run/avahi-daemon` via
  `InaccessiblePaths` on `vss-server-<network>`, `vss-<network>-postgresql`,
  and the latter's `-backup` and `-backup-check` units. Mount-point
  directories use create-only `:` `tmpfiles.d(5)` prefixes to preserve
  existing `nscd` and `systemd-resolved` ownership. When
  `services.nscd.enable`, `nscd` sets `RuntimeDirectoryPreserve=true`, and
  when `!enableNsncd` it removes `/run/nscd/nscd.pid` with `HOME=/var/empty`
  before start.
- `vss-server-<network>` (like `rgs-<network>-http`, spec 04) keeps `AF_INET`
  and `AF_INET6` without `IPAddressDeny`, so resolver masking blocks only
  Unix-socket resolvers and D-Bus while DNS over IP stays reachable.
  PostgreSQL and its backup/check units run with `PrivateNetwork=true` and
  `IPAddressDeny=any`, except under `backup.type = "s3"`, where resolver
  sockets are unmasked for endpoint DNS while `-/run/dbus` stays masked.
- Importing `nixosModules.default` with zero services enabled leaves the
  host's `tmpfiles` and `nscd` untouched.
- Logs go only to the journal at `logLevel` (default `info`). Failed get, put
  or list appear from `debug`; failed delete appears from `trace`.
- Clusters created by the module use 1 MiB WAL segments (`initdb
  --wal-segsize=1`), so an `archiveTimeout` switch writes up to 1 MiB on the
  cluster's disk rather than 16 MiB (External evidence).
- With `backup.enable` (default off), PostgreSQL archives every WAL segment
  through pgBackRest, zstd-compressed, according to `backup.type`:
  - `"posix"` (default): archives to required `backup.directory` (must be
    `null` for `"s3"`), mode `0700` owned by `vss-<network>-postgresql`;
    pgBackRest writes `0640` files and `0750` directories. `backup.s3` must be
    `null`.
  - `"s3"`: archives over TLS to an S3-compatible bucket (`backup.s3`:
    `bucket`, `region`, `endpoint` as `host[:port]` or `https://host[:port]`
    with HTTPS-only and no URL path; `path` default `"/"` with no `//` or
    trailing slash; `uriStyle` default `"host"` rejecting IP endpoints and
    dotted bucket names — use `"path"` for those; `keyFile`, `secretKeyFile`,
    and optional public `caCertFile` readable by `vss-<network>-postgresql`,
    e.g. `0644`).
    TLS verification stays on with no option to disable it. `backup.directory`
    must be `null` and `backup.encryption.enable` must be `true`. PostgreSQL
    and its backup/check units drop `PrivateNetwork` and `IPAddressDeny`,
    unmask resolver sockets while keeping `-/run/dbus` masked, and allow
    `AF_UNIX`, `AF_INET` and `AF_INET6`; backup/check jobs add `Wants` and
    `After` on `network-online.target`. PostgreSQL keeps `-c listen_addresses=`
    and `--auth-host=reject` (Unix socket only).

  A segment with writes is closed and archived after `backup.archiveTimeout`
  seconds (default `60`). The module runs `CHECKPOINT` after each PostgreSQL
  start so the repository trails the cluster by at most `archiveTimeout`, from
  PostgreSQL's start.
- Every backup configuration sets `cmd=` in `pgbackrest.conf` to
  `pgbackrest-vss-<network>-postgresql-cmd`, which `restore_command` runs
  inside or outside systemd. On `archive-get`, the shim passes through exit
  `0` and `1` (absent WAL) and maps every other error to exit `255` so
  PostgreSQL aborts recovery instead of promoting a rolled-back store.
- With `backup.encryption.enable` (default `false`, required for `"s3"`),
  pgBackRest encrypts backups and archived WAL client-side with
  `repo1-cipher-type=aes-256-cbc`. `passphraseFile` is required when enabled
  and must be `null` when disabled. `passphraseFile`, `keyFile`,
  `secretKeyFile` and `caCertFile` must be absolute paths outside `/nix/store`
  and without `%` (no `LoadCredential=` specifier expansion).
- When encryption or S3 is enabled, `vss-<network>-postgresql`, `-backup` and
  `-backup-check` receive secrets via `LoadCredential=`. Under systemd,
  `pgbackrest-vss-<network>-postgresql-cmd` loads `$CREDENTIALS_DIRECTORY`
  into `PGBACKREST_REPO1_*` and exits `255` if any credential file is missing,
  unreadable or empty; outside systemd it keeps inherited
  `PGBACKREST_REPO1_*`. Local pgBackRest workers execute `cfgBin()` directly
  and inherit `PGBACKREST_REPO1_*` from `runuser`.
- `vss-<network>-postgresql-backup.service` runs on `backup.schedule` (default
  daily, persistent across downtime), takes a full backup, keeps the newest
  `backup.retention` (default `7`) backups and WAL back to the oldest, then
  verifies the repository and fails on any damage.
- `vss-<network>-postgresql-backup-check.service` runs one minute after
  activation, then hourly; takes a full backup if none exists, forces a WAL
  switch, waits for it to arrive, and fails unless pgBackRest reports status
  ok.
- Neither job starts PostgreSQL; both fail while PostgreSQL is stopped (e.g.
  during a restore) and wait on a shared lock so they never run concurrently.
- For `type = "posix"`, PostgreSQL starts even without a mount holding
  `backup.directory`, ordering itself after that mount at boot
  (`WantsMountsFor=`). Both backup jobs require the mount and fail without it.
- `psql-vss-<network>` runs `psql` on the cluster's socket and `vss_<network>`
  with the pager off. As root, it clears the environment except
  `HOME=/var/empty` and sanitised `TERM` (`dumb` if unset or outside
  `[A-Za-z0-9._+-]`) and runs as `vss-<network>` (owner of `vss_<network>`,
  able to read and write every client's store). Other callers run as
  themselves under peer auth.
- `pgbackrest-vss-<network>-postgresql` runs pgBackRest with the cluster's
  config and stanza; root runs it as `vss-<network>-postgresql`, never as
  root:
  - Plaintext POSIX: root clears the environment except `HOME=/var/empty`;
    other callers run as themselves.
  - Encrypted or S3 outside systemd: requires root. Root clears every exported
    variable in bash, keeping only `HOME=/var/empty` and `PATH` (ignoring any
    inherited `CREDENTIALS_DIRECTORY` or `PGBACKREST_*`), reads the secret
    files in bash, and hands them to `runuser --preserve-environment`. No
    secret appears in `argv`.
- For `type = "posix"`, evaluation fails if `backup.directory` contains `.` or
  `..` components, or overlaps `/tmp`, `/var/tmp`, `/run`, another cluster's
  backup directory, or any state or blocks directory of a service this flake
  runs (including `/var/lib/private/*` for `DynamicUser` units and
  `ldk-server-<network>-rpc-password` when auto-generated).
- With backups off, the units match a module without backup options.

### Legacy singleton migration

Migrating from the legacy singleton (`vss-server` and `vss-postgresql` at
`/var/lib/vss-postgresql`) to `services.lsp.vss-server.<net>` without serving
an empty store:

1. Stop `vss-server.service`. Do not restart it on the old cluster.
2. While `vss-postgresql.service` is still running, dump with peer auth (mode
   `0600`) using the running unit's PostgreSQL binary. Confirm `pg_dump` exits
   `0` before continuing, because a truncated dump can still load cleanly:
   `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-postgresql)/exe")")`
   `(umask 077; runuser -u vss-postgresql -- "$PG_BIN/pg_dump" --host=/run/vss-postgresql --dbname=vss --no-owner --no-privileges > /root/vss-migration.sql)`
3. Stop `vss-postgresql.service`. Leave `/var/lib/vss-postgresql` in place
   through step 4 so the orphan guard prevents initialising an empty cluster.
4. Change the NixOS config from `services.lsp.vss-server` (or
   `services.vss-server`) to `services.lsp.vss-server.<net>`. Carry over
   `port`, `bindAddress` and `firewall` (only `mainnet` keeps port `8080`).
   Set a fresh `backup.directory` so the old backup repository stays untouched
   until the first new backup completes. Run `nixos-rebuild switch` and expect
   a non-zero exit: the orphan guard intentionally fails
   `vss-<net>-postgresql.service`, keeping `vss-server-<net>.service` from
   binding or serving an empty store.
5. Stop `vss-server-<net>.service` and `vss-<net>-postgresql.service`. Move
   `/var/lib/vss-postgresql` aside
   (`mv /var/lib/vss-postgresql /root/vss-postgresql.pre-network.bak`), reset
   start limits
   (`systemctl reset-failed vss-<net>-postgresql.service vss-server-<net>.service`),
   and start `vss-<net>-postgresql.service`.
6. Restore atomically as `vss-<net>` through peer auth before
   `vss-server-<net>` creates `vss_db`:
   `PG_BIN=$(dirname "$(readlink -f "/proc/$(systemctl show -P MainPID vss-<net>-postgresql)/exe")")`
   `runuser -u vss-<net> -- "$PG_BIN/psql" --host=/run/vss-<net>-postgresql --dbname=vss_<net> --single-transaction --set=ON_ERROR_STOP=1 < /root/vss-migration.sql`
7. Only after step 6 exits `0`, start `vss-server-<net>.service` and verify
   reads. Then run `systemctl start vss-<net>-postgresql-backup-check.service`
   to confirm the first full backup completes before retiring old backups (do
   not wait for the hourly timer if its boot run already failed in step 4).

Invariant: do not reboot or run `nixos-rebuild` anywhere between steps 1 and
7. See Failure modes if migration is interrupted or spans multiple networks.

## Failure modes

- PostgreSQL exits or crashes. It restarts (explicit `systemctl stop` leaves
  it down). vss-server keeps running and reconnects on its next request;
  requests in between fail and the client sees the error.
- Permanent PostgreSQL fault (such as the version guard). After five starts in
  a window of five full start-and-stop cycles, the unit enters `failed`
  (`systemctl --failed`). vss-server gives up after five starts in a minute.
- Cluster lost without backups. Every node's state in it is lost, and a
  restoring node sees an empty store (test coins on mutinynet; channel state
  on mainnet).
- Cluster lost with backups. Restore recovers every write up to the last
  archived segment; later writes are lost (up to `archiveTimeout`, plus the
  open segment if `pg_wal` was lost with the cluster).
- Rollback funds-loss hazard (inferred from rust-lightning, External
  evidence). A restore costs any client that wrote after the restore point
  more than those writes: its stored `ChannelManager` normally lags its
  monitors, so at startup LDK force-closes and broadcasts the monitor's newest
  commitment, which the client has since revoked, letting the peer take the
  channel under BOLT 5 (otherwise the client refuses to start or aborts at
  reconnect). Such a client must not start against the restored store; recover
  by LDK's procedure (empty `ChannelManager` and no monitors after peer
  force-close). A client cannot self-detect rollback because ldk-node writes
  every key unconditionally.
- Missing backup secret file (`passphraseFile`, `keyFile` or `secretKeyFile`).
  Unlike an unmounted POSIX backup disk, `LoadCredential=` fails
  `vss-<network>-postgresql.service` and both backup jobs at `ExecStartPre`
  with `status=243/CREDENTIALS`.
- Archive or S3 failure during `archive-get` recovery replay, or missing,
  unreadable or empty credential in `pgbackrest-vss-<network>-postgresql-cmd`.
  The shim maps any exit other than `0` or `1` to `255`; PostgreSQL aborts
  recovery with `FATAL` and keeps `recovery.signal` instead of promoting a
  stale store. Failed recovery starts count toward PostgreSQL's
  `startLimitBurst = 5`, so an S3 outage that exhausts the burst leaves the
  unit failed even after S3 returns until `systemctl reset-failed`.
- Switching an existing plaintext repository to encrypted fails loudly in
  pgBackRest (exit `95`, `CryptoError`); create a fresh repository and stanza.
- Restore:
  1. Run `systemctl stop vss-server-<network> vss-<network>-postgresql`.
  2. If the damaged `/var/lib/vss-<network>-postgresql/<major>` is still
     present, move it aside.
  3. As root, run `pgbackrest-vss-<network>-postgresql restore` (takes the
     newest backup and replays every archived segment).
  4. Run `systemctl start vss-<network>-postgresql`, then
     `vss-<network>-postgresql-backup`, because the restored cluster starts a
     new timeline.
  5. Start `vss-server-<network>` only after every client that wrote after the
     restore point has been told not to start its node.
- Interrupted or multi-network legacy singleton migration (all recovery steps
  below are inferred and untested):
  - Between steps 1 and 4, the boot generation still enables legacy
    `vss-server.service`. If it starts after step 2's dump, clients may write
    newer rows: stop `vss-server.service` and repeat from step 2.
  - Between steps 5 and 7, `/var/lib/vss-postgresql` is moved aside and the
    new cluster initialises. A reboot or rebuild before step 6 finishes
    auto-starts `vss-server-<net>.service` on an empty database and may let
    the backup check tie the fresh `backup.directory` to the empty cluster's
    system identifier. Recover by stopping `vss-server-<net>.service`,
    `vss-<net>-postgresql.service`, and
    `vss-<net>-postgresql-backup{,-check}.{timer,service}`; removing the empty
    `/var/lib/vss-<net>-postgresql`; moving the new `backup.directory`
    contents aside (never the legacy repository); and resuming at step 5's
    `reset-failed` (skipping the `mv`).
  - If step 4 enables multiple networks that shared the singleton, stop every
    enabled `vss-server-<net>.service` and `vss-<net>-postgresql.service`,
    move `/var/lib/vss-postgresql` aside once, and run step 5's `reset-failed`
    and start plus step 6 for every network before starting any
    `vss-server-<net>.service` in step 7.
- Archiving fails (unwritable/missing directory or full disk). PostgreSQL
  keeps segments in `pg_wal` and retries, VSS keeps serving, the check fails
  within the hour, and `pg_wal` grows until archiving resumes.
- Repository disk unmounted (`type = "posix"`). PostgreSQL starts and VSS
  serves; archiving fails and leaves at most an empty directory beneath the
  mount point (only the mount-requiring jobs create a repository; running
  `pgbackrest-vss-<network>-postgresql stanza-create` by hand meanwhile would
  create one there). The check fails within the hour with "Dependency failed".
  Once mounted, archiving catches up without restart, though until PostgreSQL
  restarts the whole remounted disk is writable to it wherever file modes
  allow (mount propagates read-write into its namespace). Boot-time
  `WantsMountsFor=` mount ordering is inferred from systemd documentation and
  untested (only runtime unmount/remount is VM-tested).
- `package` declares `signatureAuth` without `sigs` (inferred from source,
  untested). Without a JWT key, vss-server exits with "No authentication
  method configured" and systemd stops after five starts in a minute; if built
  with `--cfg noop_authorizer`, it serves without auth instead.
- S3 endpoint DNS resolution and `backup.s3.uriStyle = "host"` inside the
  relaxed S3 sandbox are inferred rather than VM-tested (VM coverage exercises
  loopback IP with `uriStyle = "path"`).
- Damaged repository. The backup unit fails after its backup with pgBackRest's
  `status: error` or error in its journal.

## Boundaries & constraints

The module owns vss-server, its PostgreSQL instance and the firewall rule for
its port. It does not own:
- Admission. Signature auth isolates storage by key but lets any key create
  storage; the named interfaces are the gatekeeper and the host decides what
  reaches them.
- TLS, rate limiting, and authentication beyond signatures.
- Multiple hosts sharing an S3 bucket, `path` and stanza name; each cluster
  requires its own bucket or `path` prefix.
- Keeping or recovering a repository cipher passphrase. Losing
  `passphraseFile` makes encrypted backups unrecoverable; switching a
  plaintext repository to encrypted requires a fresh repository and stanza.
- Off-site shipping beyond `backup.directory` for `type = "posix"`. The host's
  tool reads as root or `vss-<network>-postgresql`, and the host owns the disk
  beneath it:
  - Declare the disk's mount as a systemd mount unit (`fileSystems`) with
    `nofail` (without the unit, the jobs' mount requirement binds only to root;
    without `nofail`, a missing disk stops the boot), and set
    `x-systemd.device-timeout` to bound boot wait for a dead disk.
  - The shipping interval bounds off-site loss. Restoring from a live copy is
    inferred and untested (pgBackRest's docs do not cover copying a live
    repository, External evidence); the tool must skip `*.pgbackrest.tmp`
    files and avoid running across the backup schedule.
- Upgrading a cluster to a new PostgreSQL major version.
- Converting an existing cluster made with another WAL segment size: run
  `pg_resetwal --wal-segsize=1` on the cleanly stopped cluster, then make a
  fresh repository (old WAL has the old size and segment names may be reused,
  External evidence).

Firewall and client assumptions:
- With `firewall.managed = true`, the module checks `networking.firewall.enable`
  only, not that a firewall started or what else the host opens (global port
  allows or trusted interfaces admit vss-server too). `firewall.managed = false`
  skips that check and leaves all filtering to the host, unverified.
- The module assumes clients encrypt values and obfuscate keys (as ldk-node
  does), since the server stores verbatim payloads.

Security constraints:
- Plain HTTP on a LAN is fit for mutinynet only. The server sees ciphertext,
  sizes, timing, store id, client public key and obfuscated keys, revealing
  which keys change and how often.
- The signature-auth header signs a constant, public key and timestamp (not
  the request) and passes for 24 hours either side of now. Over plain HTTP,
  anyone who observes one request can replay its header for a day to read
  ciphertext, list keys, overwrite or delete objects (encryption prevents
  forging readable state, not destroying it). TLS closes this to the network
  but not to the TLS terminator.
- At `debug`, vss-server (via `tokio-postgres`) logs each SQL statement with
  its parameters, placing a second copy of the store in the journal.

## External evidence

### vss-server

Pinned at `lightningdevkit/vss-server` `406370659b56` and `tokio-postgres`
`0.7.16`.

- Auth docs (checked 2026-11-23): verifies JWTs, but "operators must provide
  their own token issuance service" (`README.md:104`); signature auth
  "**must** be paired with a network-level gatekeeper" (`README.md:109`).
- Signature payload (checked 2026-11-23): signs `SIGNING_CONSTANT`, public key
  and timestamp, accepted within 24 hours of now
  (`auth-impls/src/signature.rs:58-84`).
- HTTP paths and default features (checked 2026-11-23): `/vss`, `/metrics`,
  four API paths, and `400` for any other (`server/src/vss_service.rs:68,82,93-139`);
  default Cargo features are `jwt`, `sigs` and `postgres-native-tls`
  (`server/Cargo.toml:13`).
- Authoriser selection (checked 2026-12-13): with `jwt`, uses JWT only when
  `rsa_pem` is set (`VSS_JWT_RSA_PEM` or first-arg config file,
  `server/src/util/config.rs:10,163-166`, `server/src/main.rs:40-45`); else
  signatures with `sigs`; else under `--cfg noop_authorizer`, serves via
  `NoopAuthorizer` warning "No authentication method configured, all storage
  with the same store id will be commingled." (`server/src/main.rs:92-131`;
  used for local test mode in `docs/getting-started.md:122-125` ("Do not
  expose this mode outside a local test environment") and
  `.github/workflows/server-tests.yml:50`); else exits with "No authentication
  method configured".
- DSN, sockets, reconnect, and logging (checked 2026-11-23): DSN is
  `postgresql://user:password@address/db` with mandatory password
  (`server/src/util/config.rs:199,214`); `tokio-postgres 0.7.16` parses a
  percent-encoded socket directory as host (`src/config.rs:198`) and logs
  statement parameters at `debug` (`src/query.rs:20-30,45`). Console logs go
  to stdout/stderr alongside the file under one level for all crates
  (`server/src/util/logger.rs:63,83-84,93-115`), with request failures at
  `debug` (get/put/list) and `trace` (delete)
  (`server/src/vss_service.rs:152,168,183,197`). Dead PostgreSQL connections
  reconnect before a query (`impls/src/postgres_store.rs:122`).
- Versioning (checked 2026-12-04): writing version `-1` resets a key's version
  to `1` (`impls/src/postgres_store.rs:397,470-476`); global versioning is left
  to clients (`api/src/proto/vss.proto:50-67`).
- Body size limit and DB creation (checked 2026-12-25):
  `VSS_MAX_REQUEST_BODY_SIZE` (`server/src/util/config.rs:6`) defaults to
  `MAXIMUM_REQUEST_BODY_SIZE` = 1 GiB (`server/src/vss_service.rs:25,35-51`),
  enforced after auth via `Limited::new` returning HTTP `413` `"Request body
  too large"` (`server/src/vss_service.rs:219-233`). `init_database` runs
  unquoted `CREATE DATABASE {db_name};` (`impls/src/postgres_store.rs:191`),
  requiring underscores (`vss_<network>`).

### ldk-node

- `ldk-node` `349779e` (`amackillop/ldk-node`, checked 2026-11-23):
  `build_with_vss_store` takes fixed headers and uses signature auth
  (`src/builder.rs:860-866`); data encryption key and key obfuscator derive
  from the seed (`src/io/vss_store.rs:106-108`).
- `ldk-node` `179b4b26` (locked by `lightningdevkit/ldk-server` `ceb326f4`,
  checked 2026-12-04): writes every key with version `-1` and no
  `global_version` (`src/io/vss_store.rs:568,576,614`) and drops stored
  version on read (`:551`). Rewrites the whole merged BDK `tx_graph` under one
  key whenever a persist change set touches it (`src/wallet/persist.rs:180-183`),
  syncing the on-chain wallet every 80 s by default (`src/config.rs:28`);
  inferred: incompressible `tx_graph` ciphertext dominates archived WAL.

### rust-lightning

- `rust-lightning` `d7a98064` (locked by `lightningdevkit/ldk-server`
  `ceb326f4`, checked 2026-12-04): stale `ChannelManager` against its monitor:
  "The channel will be force-closed and the latest commitment transaction from
  the ChannelMonitor broadcast" (`lightning/src/ln/channelmanager.rs:19619-19647`,
  `chain/channelmonitor.rs:4365-4378`). Stale monitor fails read with
  `DangerousValue` (`channelmanager.rs:19991-20006`); reconnect proof of being
  behind panics before broadcast (`ln/channel.rs:10825-10838`). Inferred:
  monitors persist before each message while `ChannelManager` persists lazily,
  so a rolled-back store can hold a monitor with an already-revoked newest
  commitment.

### BOLT 5

- BOLT 5 (`lightning/bolts` `191462825ae3`, checked 2026-12-04): "Revoked
  Transaction Close Handling": "the other node in the channel can use its
  revocation private key to claim all the funds from the channel's original
  funding transaction". "Failing a Channel", Requirements: "if the node knows
  or assumes its channel state is outdated: MUST NOT broadcast its *last
  commitment transaction*."

### PostgreSQL

PostgreSQL 18.7 from nixpkgs `d33083e7`.

- Dynamic shared memory (PostgreSQL 18, observed in VM, checked 2026-11-25):
  with `/dev/shm` read-only, `dynamic_shared_memory_type = posix` fails start
  ("could not open shared memory segment ... Read-only file system"), while
  `initdb` selects `sysv`; clusters initialised with writable `/dev/shm` may
  retain `posix`.
- `archive_timeout` and segment zeroing (PostgreSQL 18.7, checked 2026-12-04):
  forced switches produce full-length segments (`PostgreSQL 18 docs, 19.5.3
  Archiving`) whose remainder is zeroed for compressibility
  (`src/backend/access/transam/xlog.c:1324-1349`); an all-zero 16 MiB segment
  compresses to 541 bytes under zstd level 3 (measured).
- Checkpointer first sleep (PostgreSQL 18.7, checked 2026-12-04):
  `archive_timeout` does not fire until the checkpointer first wakes after
  start (observed: no switch in 3 min without `CHECKPOINT`, then every 10 s
  after `CHECKPOINT`, or at 30 s with `checkpoint_timeout = 30`). Inferred:
  the first sleep is computed while recovery is still in progress, skipping
  `archive_timeout` (`src/backend/postmaster/checkpointer.c:571-582`), so it
  defaults to `checkpoint_timeout` (5 min).
- WAL segment size (PostgreSQL 18.7, checked 2026-12-06): `initdb
  --wal-segsize` defaults to 16 MB (powers of 2, 1..1024); `pg_resetwal
  --wal-segsize` converts a cleanly stopped cluster, but "some segment size
  changes can cause previous WAL file names to be reused" (`initdb(1)`,
  `pg_resetwal(1)`).
- Recovery exit codes and `pg_ctl -w` (PostgreSQL 18, checked 2026-12-05 and
  2026-12-25): `restore_command` aborts recovery only on a signal or shell
  error (`runtime-config-wal.html`, verified in VM for exit `255`); `pg_ctl
  -w` returns once recovery starts, before replay finishes, even with
  `hot_standby` off (observed in a restore run, 2026-12-05).

### pgBackRest

pgBackRest 2.58.0 from nixpkgs `d33083e7`
(`pkgs/by-name/pg/pgbackrest/package.nix:23`, checked 2026-12-28).

- Modes, sockets, locks, atomic writes, `verify`, and `restore`
  (2.58.0, checked 2026-12-04):
  - `neutral-umask` (default on) sets umask `0000` and writes `0640` files and
    `0750` dirs (`src/build/config/config.yaml:852-855`,
    `src/build/help/help.xml:320`).
  - Connects via libpq to `pg1-socket-path` (`src/db/helper.c:35`);
    `archive-push` takes no lock (`src/build/config/config.yaml`); own locks
    are non-blocking (`LOCK_NB`, `src/common/lock.c:198`, `ERROR: [050]:
    unable to acquire lock`).
  - Files are written to `*.pgbackrest.tmp`, synced and renamed
    (`src/storage/posix/write.c:200-225`), and a backup's manifest is written
    last (`src/command/backup/backup.c:2463-2470`); inferred: copying a live
    POSIX repo (skipping `*.pgbackrest.tmp`) restores its newest whole backup
    plus held WAL, though pgBackRest docs do not discuss live copies.
  - `verify` outputs only under `--output=text` (default `none`,
    `src/build/config/config.yaml`), prints only on damage, and exits `0`
    either way (`src/command/verify/verify.c:1853-1886`); unparsable WAL exits
    non-zero (`ERROR: [029]`). `restore` creates a missing data directory
    (`src/command/restore/restore.c:1167`).
- pgBackRest S3, env, `cmd`, and error codes (2.58.0, checked 2026-12-25):
  - `repo1-s3-endpoint` parses host/port defaulting to HTTPS
    (`src/storage/s3/helper.c:34-38`), keeping TLS verification on with
    optional `repo1-storage-ca-file` (`src/storage/s3/helper.c:119`).
  - `PGBACKREST_*` env vars map to lowercase `-` config keys
    (`src/config/parse.c:1967-1987`). Global `cmd` overrides the binary
    written into PostgreSQL's `restore_command`
    (`src/config/parse.auto.c.inc:1525-1543`,
    `src/command/restore/restore.c:1536-1540`), while local workers invoke
    `cfgBin()` directly (`src/protocol/helper.c:221`).
  - `repo-symlink` is POSIX-only (`src/config/parse.auto.c.inc:9860-9885`;
    unresolved config-file options are ignored at
    `src/config/parse.c:2391-2395`). `repo1-path` rejects `//`
    (`src/config/parse.c:2625-2629`).
  - `archive-get` exits `1` on absent WAL and with its error code on real
    failures — e.g. `49` (`HostConnectError`), `95` (`CryptoError`), `101`
    (`ServiceError`), and `103` (`RepoInvalidError` wrapping
    `HostConnectError`, `src/command/archive/get/get.c:501`)
    (`src/command/exit.c:138`, `src/common/error/error.auto.c.inc:30,65,71`).
    `src/info/info.c:233` hints `is or was the repo encrypted?` on
    `CryptoError` (`95`); bad S3 credentials or a wrong passphrase abort
    `restore` with `BackupSetInvalidError` (`75`, after `HTTP request failed
    with 403` on `backup.info` for bad credentials).

### systemd and kernel

- `/dev/shm`, `/dev/mqueue`, and `/dev/hugepages` (systemd 260 and 262.2,
  checked 2026-11-25 and 2026-12-25): `ProtectSystem=strict` mounts the
  hierarchy read-only except `/dev`, `/proc` and `/sys` (`systemd.exec(5)`).
  Under `PrivateDevices=true` and `ProtectSystem=strict`, a unit can still
  write the host's `/dev/shm` and `/dev/mqueue` (observed in VM; `RemoveIPC`
  cleans only on stop). `PrivateIPC=true` gives private System V IPC and
  POSIX message queue
  fs (`systemd.exec(5)`). In
  `src/core/namespace.c:1072-1081,2228-2230,2490-2496,2961-2971` (systemd
  262.2), `ReadOnlyPaths=/dev` merges with `MOUNT_PRIVATE_DEV` and recursively
  remounts `/dev`, `/dev/shm` and `/dev/hugepages`, while `PrivateIPC=true`
  adds a separate `MOUNT_MQUEUEFS` entry at `/dev/mqueue` on `deny_list` that
  stays writable unless `/dev/mqueue` is also in `ReadOnlyPaths`.
- `tmpfiles.d(5)` `:` prefixes on mode, user and group create missing
  directories without resetting existing ownership (systemd 262.2, checked
  2026-12-25).
- `WantsMountsFor=` is `RequiresMountsFor=` with `Wants=` in place of
  `Requires=` (`systemd.unit(5)`, systemd 260.5, `man/systemd.unit.xml:950-956`,
  checked 2026-12-04).
- `DynamicUser`: on first boot, `initdb` failed with "could not look up
  effective user ID ... user does not exist" (observed 2026-11-22; no test
  reproduces it).

### nixpkgs

Pinned at nixpkgs `d33083e7` (checked 2026-12-28).

- `systemd.globalEnvironment`: NixOS merges it into each unit's environment
  and writes only non-null values (`nixos/lib/systemd-lib.nix:774-781`).
- PostgreSQL unit conventions: always restarts under a start limit
  (`nixos/modules/services/databases/postgresql.nix:801,863-864`) and names
  data directories by `psqlSchema`
  (`pkgs/servers/sql/postgresql/generic.nix:511`).
- Firewall backends: NixOS firewall rules
  (`networking.firewall.interfaces` included) apply only under
  `networking.firewall.enable` across every backend
  (`nixos/modules/services/networking/firewall-iptables.nix:322`,
  `firewall-nftables.nix:62`, `firewall-firewalld.nix:7`); `services.firewalld.enable`
  runs firewalld alone (`firewalld/default.nix:42,57`), and the firewalld
  backend refuses `networking.firewall.interfaces`
  (`firewall-firewalld.nix:8-15`). Inferred: with `firewall.managed = true`, a
  firewalld host with `networking.firewall.enable` can bind beyond loopback
  only without naming interfaces, and with `networking.firewall.enable` off
  `firewall.interfaces` reaches no backend.

## Open questions

- Whether to add a synchronous replica, which loses no committed write, before
  the store holds mainnet channel state. Any rollback costs the clients active
  in its window.
- Rollback detection in ldk-node: send and persist `global_version`, and
  compare it before reading channel state.
- Archived WAL grows with each client's wallet history times its sync rate,
  since ldk-node rewrites the whole `tx_graph` (External evidence; for
  illustration, rewriting a 733 KB encrypted `tx_graph` every 80 s produces
  ~0.8 GB/day of incompressible WAL). Writing only the change would be a
  client-side change.
- A patch could scope `logLevel` to vss-server's own crates, if the journal's
  size at `debug` becomes a problem.
