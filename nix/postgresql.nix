# Spec 01: a service's own PostgreSQL unit, reached only through its socket directory with peer auth, and its optional pgBackRest backups.
{
  lib,
  pkgs,
  hardening,
  inaccessiblePaths ? [ ],
}:
let
  inherit (lib)
    getExe
    getExe'
    mkEnableOption
    mkOption
    optionalAttrs
    optionals
    types
    ;

  postgresql = pkgs.postgresql_18;
  postgresTimeout = 120;
in
{
  # The options a module sets `backup` from; `name` is the cluster's unit.
  backupOptions = name: {
    enable = mkEnableOption "continuous backups of ${name}'s cluster with pgBackRest: scheduled full backups and every WAL segment, in `directory`";

    directory = mkOption {
      # Absolute, no trailing slash, no `.` or `..` component, nothing systemd or a config line would read as syntax.
      type = types.strMatching "(/[^/.[:space:]%\"'\\\\][^/[:space:]%\"'\\\\]*)+";
      example = "/mnt/backup/${name}";
      description = "pgBackRest repository: base backups and archived WAL. Put it on another disk than /var/lib. The module makes it 0700, owned by ${name}.";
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
      description = "Seconds after which PostgreSQL closes a WAL segment that has writes and archives it: the most a backup lags the cluster. A closed segment is written out in full: 1 MiB on a cluster this module created, mostly zeros.";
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
            echo "${name}: $old holds a legacy singleton cluster from ${legacyStateDir}; migrate it per specs/01-vss.md before starting ${name}" >&2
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

      ensureDatabase = pkgs.writeShellScript "${name}-ensure" ''
        psql --host=${socketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 <<'SQL'
        SELECT 'CREATE ROLE "${role}" LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${role}') \gexec
        SELECT 'CREATE DATABASE "${database}" OWNER "${role}"' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${database}') \gexec
        SQL
      '';

      # Until its first checkpoint after a start, PostgreSQL forces no archive_timeout switch (spec 01).
      wakeCheckpointer = pkgs.writeShellScript "${name}-checkpoint" ''
        psql --host=${socketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 --command=CHECKPOINT
      '';

      postgresStart = "${postgresql}/bin/postgres -D ${dataDir} -c listen_addresses= -c unix_socket_directories=${socketDir} -c dynamic_shared_memory_type=sysv";

      # Outside the cluster's own directory, so a restore leaves it alone; flock needs no cleanup.
      lockDir = "${stateDir}/pgbackrest";

      config = pkgs.writeText "${name}-pgbackrest.conf" ''
        [global]
        repo1-path=${backup.directory}
        repo1-retention-full-type=count
        repo1-retention-full=${toString backup.retention}
        repo1-symlink=n
        compress-type=zst
        start-fast=y
        lock-path=${lockDir}
        log-level-console=info
        log-level-file=off

        # One begin and end line per segment otherwise.
        [global:archive-push]
        log-level-console=warn

        [${name}]
        pg1-path=${dataDir}
        pg1-socket-path=${socketDir}
      '';

      # pgBackRest with this cluster's config and stanza: the restore and the operator call it.
      pgbackrest = pkgs.writeShellScriptBin "pgbackrest-${name}" ''
        exec ${getExe pkgs.pgbackrest} --config=${config} --stanza=${name} "$@"
      '';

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

      # The repository and lock directories, made by root before any unit that writes them.
      makeRepo = "+${getExe' pkgs.coreutils "env"} HOME=/var/empty ${getExe' pkgs.coreutils "install"} -d -m 0700 -o ${name} -g ${name} ${backup.directory} ${lockDir}";

      jobConfig = description: script: {
        inherit description;
        after = [ "${name}.service" ];
        # Never starts the cluster, say mid-restore.
        requisite = [ "${name}.service" ];
        # Fails without the repository's disk rather than write to the one beneath.
        unitConfig.RequiresMountsFor = [ backup.directory ];
        serviceConfig = hardening // {
          Type = "oneshot";
          User = name;
          IPAddressDeny = "any";
          PrivateNetwork = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          InaccessiblePaths = inaccessiblePaths;
          # `-`: makeRepo creates them, and systemd sets up the namespace before each command, makeRepo's too.
          ReadWritePaths = [
            "-${backup.directory}"
            "-${lockDir}"
          ];
          ExecStartPre = makeRepo;
          # pgBackRest's own locks never wait, so the backup and the check queue here instead.
          ExecStart = "${pkgs.util-linux}/bin/flock ${lockDir}/jobs ${script}";
        };
      };
    in
    {
      inherit socketDir;

      services = {
        ${name} = {
          inherit description;
          path = [ postgresql ];
          # Five whole cycles: three start phases and the stop, each up to the timeout, then the pause.
          startLimitIntervalSec = (4 * postgresTimeout + restartSec) * 5;
          startLimitBurst = 5;
          serviceConfig =
            hardening
            // {
              User = name;
              StateDirectory = name;
              StateDirectoryMode = "0700";
              RuntimeDirectory = name;
              RuntimeDirectoryMode = "0755";
              # Its socket is a path, which a private network namespace still reaches.
              IPAddressDeny = "any";
              PrivateNetwork = true;
              RestrictAddressFamilies = [ "AF_UNIX" ];
              InaccessiblePaths = inaccessiblePaths;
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
              ExecStartPost = [ ensureDatabase ] ++ optionals backup.enable [ "-${wakeCheckpointer}" ];
            }
            // optionalAttrs backup.enable {
              # `-`: makeRepo creates it.
              ReadWritePaths = [ "-${backup.directory}" ];
            };
          # Waits for the repository's disk at boot but serves without it; archiving retries until it is back.
          unitConfig = optionalAttrs backup.enable { WantsMountsFor = [ backup.directory ]; };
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

      packages = optionals backup.enable [ pgbackrest ];

      # For nix/backups.nix.
      backupDirectories = optionalAttrs backup.enable { "${backupOption}.directory" = backup.directory; };
      stateDirectories = [ stateDir ];
    };
}
