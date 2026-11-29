# Spec 01: a service's own PostgreSQL unit, reached only through its socket directory with peer auth.
{ pkgs, hardening }:
{
  # Unit, user, state and runtime directory name.
  name,
  description,
  # Role and the database it owns, both created at each start if missing.
  role,
  restartSec,
}:
let
  postgresql = pkgs.postgresql_18;

  socketDir = "/run/${name}";
  stateDir = "/var/lib/${name}";
  postgresTimeout = 120;
  dataDir = "${stateDir}/${postgresql.psqlSchema}";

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
    initdb --pgdata=${dataDir}.new --auth-local=peer --auth-host=reject \
      --encoding=UTF8 --locale=C --no-instructions
    mv -T ${dataDir}.new ${dataDir}
  '';

  ensureDatabase = pkgs.writeShellScript "${name}-ensure" ''
    psql --host=${socketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 <<'SQL'
    SELECT 'CREATE ROLE "${role}" LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${role}') \gexec
    SELECT 'CREATE DATABASE "${role}" OWNER "${role}"' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '${role}') \gexec
    SQL
  '';
in
{
  inherit socketDir;

  service = {
    inherit description;
    path = [ postgresql ];
    # Five whole cycles: three start phases and the stop, each up to the timeout, then the pause.
    startLimitIntervalSec = (4 * postgresTimeout + restartSec) * 5;
    startLimitBurst = 5;
    serviceConfig = hardening // {
      User = name;
      StateDirectory = name;
      StateDirectoryMode = "0700";
      RuntimeDirectory = name;
      RuntimeDirectoryMode = "0755";
      # Its socket is a path, which a private network namespace still reaches.
      IPAddressDeny = "any";
      PrivateNetwork = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
      Restart = "always";
      RestartSec = restartSec;
      Type = "notify";
      # Fast shutdown: https://www.postgresql.org/docs/current/server-shutdown.html
      KillSignal = "SIGINT";
      KillMode = "mixed";
      TimeoutSec = postgresTimeout;
      ExecStartPre = initdb;
      # /dev/shm is read-only, so a cluster whose initdb chose posix shared memory would not start.
      ExecStart = "${postgresql}/bin/postgres -D ${dataDir} -c listen_addresses= -c unix_socket_directories=${socketDir} -c dynamic_shared_memory_type=sysv";
      ExecStartPost = ensureDatabase;
    };
  };
}
