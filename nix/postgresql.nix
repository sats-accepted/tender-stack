# Spec: specs/architecture.md: a service's own PostgreSQL unit, reached only through its socket directory with peer auth, and its optional pgBackRest backups.
{
  lib,
  pkgs,
  hardening,
  inaccessiblePaths ? [ ],
}:
let
  inherit (lib)
    concatMapStringsSep
    concatStringsSep
    escapeShellArg
    getExe
    getExe'
    mkEnableOption
    mkOption
    optionalAttrs
    optionals
    optionalString
    types
    ;

  postgresql = pkgs.postgresql_18;
  postgresTimeout = 120;
  address = import ./address.nix lib;

  secretFileType =
    types.addCheck (types.pathWith {
      inStore = false;
      absolute = true;
    }) (p: !lib.hasInfix "%" (toString p))
    // {
      description = "absolute path outside /nix/store without '%'";
    };

  validPortStr =
    p:
    let
      m = builtins.match "([1-9][0-9]{0,4})" p;
      n = lib.toIntBase10 p;
    in
    m != null && n >= 1 && n <= 65535;

  s3EndpointHost =
    s:
    let
      rest = lib.removePrefix "https://" s;
      mBracket = builtins.match "\\[([0-9A-Fa-f:]+)](:([0-9]+))?" rest;
      mPlain = builtins.match "([^:/?#[:space:]=]+)(:([0-9]+))?" rest;
    in
    if lib.hasInfix "://" rest then
      null
    else if mBracket != null then
      {
        host = builtins.elemAt mBracket 0;
        port = builtins.elemAt mBracket 2;
        bracketed = true;
      }
    else if mPlain != null then
      {
        host = builtins.elemAt mPlain 0;
        port = builtins.elemAt mPlain 2;
        bracketed = false;
      }
    else
      null;

  isValidS3Endpoint =
    s:
    let
      parsed = s3EndpointHost s;
    in
    parsed != null
    && (parsed.port == null || validPortStr parsed.port)
    && (
      if parsed.bracketed then
        address.isIPv6 parsed.host
      else
        address.isIPv4 parsed.host || address.isDnsHostname parsed.host
    );
in
{
  # The options a module sets `backup` from; `name` is the cluster's unit.
  backupOptions = name: {
    enable = mkEnableOption "continuous backups of ${name}'s cluster with pgBackRest: scheduled full backups and every WAL segment";

    type = mkOption {
      type = types.enum [
        "posix"
        "s3"
      ];
      default = "posix";
      description = "Repository storage backend: a local filesystem `directory` (`posix`) or an S3-compatible bucket over TLS (`s3`, which requires `encryption.enable = true`).";
    };

    directory = mkOption {
      # Absolute, no trailing slash, no `.` or `..` component, nothing systemd or a config line would read as syntax.
      type = types.nullOr (types.strMatching "(/[^/.[:space:]%\"'\\\\][^/[:space:]%\"'\\\\]*)+");
      default = null;
      example = "/mnt/backup/${name}";
      description = "pgBackRest repository directory when `type = \"posix\"` (required when enabled with `posix`, must be `null` with `s3`). Put it on another disk than /var/lib. The module makes it 0700, owned by ${name}.";
    };

    encryption = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = "Encrypt repository backups and archived WAL client-side with AES-256-CBC (`repo1-cipher-type=aes-256-cbc`). Required for `type = \"s3\"`. Switching an existing plaintext repository to encrypted requires a fresh repository and stanza; losing the passphrase loses all backups.";
      };

      passphraseFile = mkOption {
        type = types.nullOr secretFileType;
        default = null;
        example = "/run/secrets/${name}-pgbackrest-pass";
        description = "Absolute path outside `/nix/store` to a file holding the pgBackRest repository cipher passphrase (`PGBACKREST_REPO1_CIPHER_PASS`). Loaded by systemd via `LoadCredential=` or read as root by `pgbackrest-${name}`.";
      };
    };

    s3 = mkOption {
      type = types.nullOr (
        types.submodule {
          options = {
            bucket = mkOption {
              type = types.strMatching "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]";
              example = "lsp-backups";
              description = "S3 bucket name.";
            };

            endpoint = mkOption {
              type = types.addCheck types.str isValidS3Endpoint // {
                description = "HTTPS S3 endpoint as host[:port] or https://host[:port] (IPv4, bracketed IPv6, or DNS hostname; no path or non-HTTPS scheme)";
              };
              example = "s3.example.org";
              description = "HTTPS S3 endpoint host (with optional `:port` or `https://` scheme). pgBackRest defaults to HTTPS when no scheme is given; non-HTTPS schemes and URL paths are rejected.";
            };

            region = mkOption {
              type = types.strMatching "[A-Za-z0-9_-]+";
              example = "us-east-1";
              description = "S3 region name.";
            };

            path = mkOption {
              # Rejects //, which pgBackRest refuses at runtime (src/config/parse.c:2625-2629).
              type = types.strMatching "(/|(/[^/[:space:]=]+)+)";
              default = "/";
              example = "/vss-mainnet";
              description = "In-bucket repository prefix (`repo1-path`), starting with `/` and without `//` or trailing slash.";
            };

            uriStyle = mkOption {
              type = types.enum [
                "host"
                "path"
              ];
              default = "host";
              description = "S3 URI addressing style (`repo1-s3-uri-style`).";
            };

            keyFile = mkOption {
              type = secretFileType;
              example = "/run/secrets/${name}-s3-key";
              description = "Absolute path outside `/nix/store` to a file holding the S3 access key (`PGBACKREST_REPO1_S3_KEY`).";
            };

            secretKeyFile = mkOption {
              type = secretFileType;
              example = "/run/secrets/${name}-s3-secret";
              description = "Absolute path outside `/nix/store` to a file holding the S3 secret key (`PGBACKREST_REPO1_S3_KEY_SECRET`).";
            };

            caCertFile = mkOption {
              type = types.nullOr secretFileType;
              default = null;
              example = "/etc/ssl/certs/s3-ca.crt";
              description = "Optional absolute path outside `/nix/store` to a public CA certificate readable by `${name}` (for example mode `0644`), passed via `repo1-storage-ca-file`. TLS verification is always enabled.";
            };
          };
        }
      );
      default = null;
      description = "S3-compatible repository settings when `type = \"s3\"` (must be `null` when `type = \"posix\"`). Two hosts must not share the same bucket, `path`, and stanza name.";
    };

    schedule = mkOption {
      type = types.nonEmptyStr;
      default = "daily";
      description = "When the full backup runs, as systemd's OnCalendar; a missed run starts at boot.";
    };

    retention = mkOption {
      # pgBackRest's own bounds for repo1-retention-full.
      type = types.ints.between 1 9999999;
      default = 7;
      description = "Full backups kept; WAL is kept back to the oldest of them.";
    };

    archiveTimeout = mkOption {
      # PostgreSQL's own bounds for archive_timeout, 0 (off) excluded.
      type = types.ints.between 1 1073741823;
      default = 60;
      description = "Seconds after which PostgreSQL forces a WAL segment switch when there have been writes so `archive_command` can archive it. Does not bound archive delivery lag when the backup repository is unreachable or `archive_command` falls behind. A closed segment is written out in full: 1 MiB on a cluster this module created, mostly zeros.";
    };
  };

  cluster =
    {
      # Unit, user, state and runtime directory name.
      name,
      description,
      # Role created at each start if missing, and the database it owns.
      role,
      database ? role,
      # The operator's psql wrapper, run as `role`.
      cliName,
      # Optional legacy singleton state directory that blocks empty initdb until migrated.
      legacyStateDir ? null,
      restartSec,
      # A value of backupOptions, and where the module declares it, for messages.
      backup ? {
        enable = false;
      },
      backupOption ? null,
    }:
    let
      socketDir = "/run/${name}";
      stateDir = "/var/lib/${name}";
      dataDir = "${stateDir}/${postgresql.psqlSchema}";

      checkLegacy = pkgs.writeShellScript "${name}-check-legacy" ''
        set -euo pipefail
        [ -e ${dataDir}/PG_VERSION ] && exit 0
        for old in ${legacyStateDir}/*/PG_VERSION; do
          if [ -e "$old" ]; then
            echo "${name}: $old holds a legacy singleton cluster from ${legacyStateDir}; migrate it per specs/architecture.md before starting ${name}" >&2
            exit 1
          fi
        done
      '';

      initdb = pkgs.writeShellScript "${name}-init" ''
        set -euo pipefail
        [ -e ${dataDir}/PG_VERSION ] && exit 0
        rm -rf ${dataDir}.new
        for old in ${stateDir}/*/PG_VERSION; do
          if [ -e "$old" ]; then
            echo "$old holds a cluster ${dataDir} lacks: upgrade it with pg_upgrade first" >&2
            exit 1
          fi
        done
        # initdb writes PG_VERSION before it finishes.
        # An archive_timeout switch writes out the rest of its segment.
        initdb --pgdata=${dataDir}.new --auth-local=peer --auth-host=reject \
          --encoding=UTF8 --locale=C --wal-segsize=1 --no-instructions
        mv -T ${dataDir}.new ${dataDir}
      '';

      # PostgreSQL 18 sends sd_notify READY=1 before WAL archive recovery ends (specs/upstream-evidence.md).
      waitForRecovery = pkgs.writeShellScript "${name}-wait-recovery" ''
        set -euo pipefail
        last_err=""
        while true; do
          if out=$(psql --host=${socketDir} --dbname=postgres --no-psqlrc --tuples-only --no-align --command='SELECT pg_is_in_recovery()' 2>&1); then
            [ "$out" = f ] && exit 0
            last_err=""
          elif [ "$out" != "$last_err" ]; then
            printf '%s\n' "$out" >&2
            last_err=$out
          fi
          if [ -z "''${MAINPID:-}" ] || ! kill -0 "$MAINPID" 2>/dev/null; then
            echo "${name}: postmaster exited before recovery completed" >&2
            exit 1
          fi
          sleep 0.2
        done
      '';

      ensureDatabase = pkgs.writeShellScript "${name}-ensure" ''
        psql --host=${socketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 <<'SQL'
        SELECT 'CREATE ROLE "${role}" LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${role}') \gexec
        SELECT 'CREATE DATABASE "${database}" OWNER "${role}"' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${database}') \gexec
        SQL
      '';

      # Until its first checkpoint after a start, PostgreSQL forces no archive_timeout switch (specs/upstream-evidence.md).
      wakeCheckpointer = pkgs.writeShellScript "${name}-checkpoint" ''
        psql --host=${socketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 --command=CHECKPOINT
      '';

      postgresStart = "${postgresql}/bin/postgres -D ${dataDir} -c listen_addresses= -c unix_socket_directories=${socketDir} -c dynamic_shared_memory_type=sysv -c fsync=on -c synchronous_commit=on -c full_page_writes=on";

      # Outside the cluster's own directory, so a restore leaves it alone; flock needs no cleanup.
      lockDir = "${stateDir}/pgbackrest";

      backupType = backup.type or "posix";
      isPosix = backup.enable && backupType == "posix";
      isS3 = backup.enable && backupType == "s3";
      isEncrypted = backup.enable && (backup.encryption.enable or false);
      hasSecrets = isEncrypted || isS3;
      optPrefix = if backupOption != null then backupOption else "${name}.backup";
      posixDir = if isPosix && (backup.directory or null) != null then backup.directory else null;
      s3Cfg = if isS3 then (backup.s3 or null) else null;
      passphraseFile = if isEncrypted then (backup.encryption.passphraseFile or null) else null;

      s3EndpointIsIp =
        s3Cfg != null
        && (
          let
            parsed = s3EndpointHost s3Cfg.endpoint;
          in
          parsed != null && (address.isIPv4 parsed.host || address.isIPv6 parsed.host)
        );

      backupAssertions = [
        {
          assertion = !isPosix || (backup.directory or null) != null;
          message = "${optPrefix}.directory must be set when ${optPrefix}.enable is true and ${optPrefix}.type is \"posix\".";
        }
        {
          assertion = !isS3 || (backup.directory or null) == null;
          message = "${optPrefix}.directory must be null when ${optPrefix}.type is \"s3\": use ${optPrefix}.s3.path for the in-bucket prefix.";
        }
        {
          assertion = !isS3 || (backup.s3 or null) != null;
          message = "${optPrefix}.s3 must be set when ${optPrefix}.enable is true and ${optPrefix}.type is \"s3\".";
        }
        {
          assertion = !isPosix || (backup.s3 or null) == null;
          message = "${optPrefix}.s3 must be null when ${optPrefix}.type is \"posix\": set ${optPrefix}.type = \"s3\" or unset ${optPrefix}.s3.";
        }
        {
          assertion = !isS3 || (backup.encryption.enable or false);
          message = "${optPrefix}.encryption.enable must be true when ${optPrefix}.type is \"s3\": S3 backups require client-side encryption.";
        }
        {
          assertion = !isEncrypted || (backup.encryption.passphraseFile or null) != null;
          message = "${optPrefix}.encryption.passphraseFile must be set when ${optPrefix}.encryption.enable is true.";
        }
        {
          assertion = !backup.enable || isEncrypted || (backup.encryption.passphraseFile or null) == null;
          message = "${optPrefix}.encryption.passphraseFile is set while ${optPrefix}.encryption.enable is false: enable encryption or unset passphraseFile.";
        }
        {
          assertion = s3Cfg == null || s3Cfg.uriStyle != "host" || !s3EndpointIsIp;
          message = "${optPrefix}.s3.uriStyle \"host\" cannot be used with an IP endpoint (${s3Cfg.endpoint}): set ${optPrefix}.s3.uriStyle = \"path\" or use a DNS hostname.";
        }
        {
          assertion = s3Cfg == null || s3Cfg.uriStyle != "host" || !lib.hasInfix "." s3Cfg.bucket;
          message = "${optPrefix}.s3.uriStyle \"host\" cannot be used with a dotted bucket name (${s3Cfg.bucket}): set ${optPrefix}.s3.uriStyle = \"path\" or use a bucket name without dots.";
        }
      ];

      secretSpecs =
        optionals (passphraseFile != null) [
          {
            cred = "pgbackrest-cipher-pass";
            env = "PGBACKREST_REPO1_CIPHER_PASS";
            file = toString passphraseFile;
          }
        ]
        ++ optionals (s3Cfg != null) [
          {
            cred = "pgbackrest-s3-key";
            env = "PGBACKREST_REPO1_S3_KEY";
            file = toString s3Cfg.keyFile;
          }
          {
            cred = "pgbackrest-s3-key-secret";
            env = "PGBACKREST_REPO1_S3_KEY_SECRET";
            file = toString s3Cfg.secretKeyFile;
          }
        ];

      credentials = map (s: "${s.cred}:${s.file}") secretSpecs;

      # Local pgBackRest workers run cfgBin() directly (src/protocol/helper.c:221) and inherit PGBACKREST_REPO1_* from runuser.
      pgbackrestCmd = pkgs.writeShellScript "pgbackrest-${name}-cmd" ''
        set -euo pipefail
        ${optionalString hasSecrets ''
          if [ -n "''${CREDENTIALS_DIRECTORY:-}" ]; then
          ${concatMapStringsSep "\n" (s: ''
            if [ ! -r "$CREDENTIALS_DIRECTORY/${s.cred}" ] || ! val=$(<"$CREDENTIALS_DIRECTORY/${s.cred}"); then
              echo "pgbackrest-${name}: credential ${s.cred} is missing or unreadable" >&2
              exit 255
            fi
            if [ -z "$val" ]; then
              echo "pgbackrest-${name}: credential ${s.cred} is empty" >&2
              exit 255
            fi
            export ${s.env}="$val"
          '') secretSpecs}
          fi
        ''}
        is_archive_get=0
        for arg in "$@"; do
          if [ "$arg" = "archive-get" ]; then
            is_archive_get=1
            break
          fi
        done
        # Map non-0/1 archive-get errors to 255 so PostgreSQL aborts recovery instead of treating them as absent WAL.
        if [ "$is_archive_get" -eq 1 ]; then
          set +e
          ${getExe pkgs.pgbackrest} "$@"
          rc=$?
          set -e
          if [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then
            exit "$rc"
          fi
          echo "pgbackrest-${name}: archive-get failed with exit $rc; aborting recovery (255) to prevent stale promotion" >&2
          exit 255
        fi
        exec ${getExe pkgs.pgbackrest} "$@"
      '';

      repoPath =
        if isS3 then
          (if s3Cfg != null then s3Cfg.path else "/")
        else if posixDir != null then
          posixDir
        else
          "";

      configLines = [
        "[global]"
        "cmd=${pgbackrestCmd}"
        "repo1-path=${repoPath}"
        "repo1-retention-full-type=count"
        "repo1-retention-full=${toString backup.retention}"
      ]
      # POSIX-only option (src/config/parse.auto.c.inc:9882-9884).
      ++ optionals isPosix [ "repo1-symlink=n" ]
      ++ optionals isEncrypted [ "repo1-cipher-type=aes-256-cbc" ]
      ++ optionals (s3Cfg != null) (
        [
          "repo1-type=s3"
          "repo1-s3-bucket=${s3Cfg.bucket}"
          "repo1-s3-endpoint=${s3Cfg.endpoint}"
          "repo1-s3-region=${s3Cfg.region}"
          "repo1-s3-uri-style=${s3Cfg.uriStyle}"
        ]
        ++ optionals (s3Cfg.caCertFile != null) [ "repo1-storage-ca-file=${toString s3Cfg.caCertFile}" ]
      )
      ++ [
        "compress-type=zst"
        "start-fast=y"
        "lock-path=${lockDir}"
        "log-level-console=info"
        "log-level-file=off"
        ""
        "# One begin and end line per segment otherwise."
        "[global:archive-push]"
        "log-level-console=warn"
        ""
        "[${name}]"
        "pg1-path=${dataDir}"
        "pg1-socket-path=${socketDir}"
      ];

      config = pkgs.writeText "${name}-pgbackrest.conf" (concatStringsSep "\n" configLines + "\n");

      psql =
        let
          command = "${postgresql}/bin/psql --host=${socketDir} --dbname=${database} --pset=pager=off";
        in
        pkgs.writeShellScriptBin cliName ''
          set -euo pipefail
          uid=$(${getExe' pkgs.coreutils "id"} -u)
          if [ "$uid" -eq 0 ]; then
            case "''${TERM:-}" in
              *[!a-zA-Z0-9._+-]*|"") term=dumb ;;
              *) term=$TERM ;;
            esac
            exec ${getExe' pkgs.coreutils "env"} -i HOME=/var/empty TERM="$term" \
              ${getExe' pkgs.util-linux "runuser"} -u ${role} -- ${command} "$@"
          fi
          exec ${command} "$@"
        '';

      # pgBackRest with this cluster's config and stanza: the restore and the operator call it.
      pgbackrest = pkgs.writeShellScriptBin "pgbackrest-${name}" (
        if hasSecrets then
          ''
            set -euo pipefail
            uid=$(${getExe' pkgs.coreutils "id"} -u)
            if [ "$uid" -ne 0 ] && [ -n "''${CREDENTIALS_DIRECTORY:-}" ]; then
              exec ${pgbackrestCmd} --config=${config} --stanza=${name} "$@"
            fi
            if [ "$uid" -ne 0 ]; then
              echo "pgbackrest-${name}: run as root to read backup credentials outside systemd" >&2
              exit 1
            fi
            while IFS= read -r var; do
              unset "$var" 2>/dev/null || true
            done < <(compgen -e)
            export HOME=/var/empty PATH=${pkgs.coreutils}/bin
            ${concatMapStringsSep "\n" (s: ''
              val=$(<${escapeShellArg s.file})
              if [ -z "$val" ]; then
                echo "pgbackrest-${name}: secret file ${s.file} is empty" >&2
                exit 1
              fi
              export ${s.env}="$val"
            '') secretSpecs}
            exec ${getExe' pkgs.util-linux "runuser"} -u ${name} --preserve-environment -- ${getExe pkgs.pgbackrest} --config=${config} --stanza=${name} "$@"
          ''
        else
          ''
            set -euo pipefail
            uid=$(${getExe' pkgs.coreutils "id"} -u)
            if [ "$uid" -eq 0 ]; then
              exec ${getExe' pkgs.coreutils "env"} -i HOME=/var/empty \
                ${getExe' pkgs.util-linux "runuser"} -u ${name} -- ${pgbackrestCmd} --config=${config} --stanza=${name} "$@"
            fi
            exec ${pgbackrestCmd} --config=${config} --stanza=${name} "$@"
          ''
      );

      pgbackrestExe = getExe pgbackrest;

      # `verify` prints the damage it counts only with --output=text, and exits 0; damage it cannot read is an error exit.
      verify = pkgs.writeShellScript "${name}-verify" ''
        set -uo pipefail
        out=$(${pgbackrestExe} verify --output=text --log-level-console=warn --log-level-stderr=off)
        status=$?
        if [ "$status" != 0 ] || [ -n "$out" ]; then
          printf '%s\n' "$out" >&2
          exit 1
        fi
      '';

      check = pkgs.writeShellScript "${name}-backup-check" ''
        set -euo pipefail
        status() { ${pgbackrestExe} info --output=json | ${getExe pkgs.jq} '.[0].status.code'; }
        ${pgbackrestExe} stanza-create
        # No backup yet, as on the first run after enabling: take one rather than wait for the schedule.
        if [ "$(status)" = 2 ]; then
          ${pgbackrestExe} backup --type=full
        fi
        ${pgbackrestExe} check
        code=$(status)
        if [ "$code" != 0 ]; then
          ${pgbackrestExe} info >&2
          echo "${name}: pgBackRest status $code" >&2
          exit 1
        fi
      '';

      # The repository (for POSIX) and lock directories, made by root before any unit that writes them.
      makeRepo =
        "+${getExe' pkgs.coreutils "env"} HOME=/var/empty ${getExe' pkgs.coreutils "install"} -d -m 0700 -o ${name} -g ${name}"
        + optionalString (posixDir != null) " ${posixDir}"
        + " ${lockDir}";

      networkHardening =
        if isS3 then
          {
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
            # Keep D-Bus masked while resolver sockets stay open for S3 endpoint DNS.
            InaccessiblePaths = [ "-/run/dbus" ];
          }
        else
          {
            IPAddressDeny = "any";
            PrivateNetwork = true;
            RestrictAddressFamilies = [ "AF_UNIX" ];
            InaccessiblePaths = inaccessiblePaths;
          };

      jobConfig = description: script: {
        inherit description;
        wants = optionals isS3 [ "network-online.target" ];
        after = [ "${name}.service" ] ++ optionals isS3 [ "network-online.target" ];
        # Never starts the cluster, say mid-restore.
        requisite = [ "${name}.service" ];
        # Fails without the repository's disk rather than write to the one beneath.
        unitConfig = optionalAttrs (posixDir != null) { RequiresMountsFor = [ posixDir ]; };
        serviceConfig =
          hardening
          // networkHardening
          // {
            Type = "oneshot";
            User = name;
            # `-`: makeRepo creates them, and systemd sets up the namespace before each command, makeRepo's too.
            ReadWritePaths = optionals (posixDir != null) [ "-${posixDir}" ] ++ [ "-${lockDir}" ];
            ExecStartPre = makeRepo;
            # pgBackRest's own locks never wait, so the backup and the check queue here instead.
            ExecStart = "${pkgs.util-linux}/bin/flock ${lockDir}/jobs ${script}";
          }
          // optionalAttrs (credentials != [ ]) { LoadCredential = credentials; };
      };
    in
    {
      inherit socketDir;
      assertions = backupAssertions;

      services = {
        ${name} = {
          inherit description;
          path = [ postgresql ];
          # Five whole cycles: three start phases and the stop, each up to the timeout, then the pause.
          startLimitIntervalSec = (4 * postgresTimeout + restartSec) * 5;
          startLimitBurst = 5;
          serviceConfig =
            hardening
            // networkHardening
            // {
              User = name;
              StateDirectory = name;
              StateDirectoryMode = "0700";
              RuntimeDirectory = name;
              RuntimeDirectoryMode = "0755";
              Restart = "always";
              RestartSec = restartSec;
              Type = "notify";
              # Fast shutdown: https://www.postgresql.org/docs/current/server-shutdown.html
              KillSignal = "SIGINT";
              KillMode = "mixed";
              TimeoutSec = postgresTimeout;
              ExecStartPre =
                optionals (legacyStateDir != null) [
                  "+${getExe' pkgs.coreutils "env"} HOME=/var/empty ${checkLegacy}"
                ]
                ++ optionals backup.enable [ makeRepo ]
                ++ [ initdb ];
              # /dev/shm is read-only, so a cluster whose initdb chose posix shared memory would not start.
              ExecStart =
                if backup.enable then
                  # `%%` escapes systemd's specifiers; PostgreSQL reads `%p` as the segment's path.
                  "${postgresStart} -c archive_mode=on -c archive_timeout=${toString backup.archiveTimeout} \"-carchive_command=${pgbackrestExe} archive-push %%p\""
                else
                  postgresStart;
              ExecStartPost = [
                waitForRecovery
                ensureDatabase
              ]
              ++ optionals backup.enable [ "-${wakeCheckpointer}" ];
            }
            // optionalAttrs (posixDir != null) {
              # `-`: makeRepo creates it.
              ReadWritePaths = [ "-${posixDir}" ];
            }
            // optionalAttrs (credentials != [ ]) { LoadCredential = credentials; };
          # Waits for the repository's disk at boot but serves without it; archiving retries until it is back.
          unitConfig = optionalAttrs (posixDir != null) { WantsMountsFor = [ posixDir ]; };
        };
      }
      // optionalAttrs backup.enable {
        "${name}-backup" = jobConfig "Full pgBackRest backup of ${name}, then expire and verify" (
          pkgs.writeShellScript "${name}-backup" ''
            set -euo pipefail
            ${pgbackrestExe} stanza-create
            ${pgbackrestExe} backup --type=full
            ${verify}
          ''
        );

        "${name}-backup-check" = jobConfig "Check that ${name} archives WAL and has a valid backup" check;
      };

      timers = optionalAttrs backup.enable {
        "${name}-backup" = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = backup.schedule;
            Persistent = true;
          };
        };

        "${name}-backup-check" = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            # A minute after boot or a switch that enables it, then hourly.
            OnActiveSec = "1min";
            OnCalendar = "hourly";
          };
        };
      };

      packages = [ psql ] ++ optionals backup.enable [ pgbackrest ];

      # For nix/backups.nix.
      backupDirectories = optionalAttrs (posixDir != null) { "${backupOption}.directory" = posixDir; };
      stateDirectories = [ stateDir ];
    };
}
