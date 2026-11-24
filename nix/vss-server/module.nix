# Spec 01: VSS, the vss-server module and its own PostgreSQL.
packages:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    genAttrs
    getExe
    mkEnableOption
    mkIf
    mkOption
    types
    ;

  cfg = config.services.vss-server;
  onLoopback = lib.hasPrefix "127." cfg.bindAddress;
  package = packages.${pkgs.stdenv.hostPlatform.system}.vss-server;
  postgresql = pkgs.postgresql_18;

  socketDir = "/run/vss-postgresql";
  stateDir = "/var/lib/vss-postgresql";
  postgresTimeout = 120;
  restartSec = 5;
  dataDir = "${stateDir}/${postgresql.psqlSchema}";

  initdb = pkgs.writeShellScript "vss-postgresql-init" ''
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

  hardening = {
    CapabilityBoundingSet = "";
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    NoNewPrivileges = true;
    PrivateDevices = true;
    PrivateTmp = true;
    ProcSubset = "pid";
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHome = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    ProtectSystem = "strict";
    RemoveIPC = true;
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
    ];
    UMask = "0077";
  };

  ensureDatabase = pkgs.writeShellScript "vss-postgresql-ensure" ''
    psql --host=${socketDir} --dbname=postgres --no-psqlrc --set=ON_ERROR_STOP=1 <<'SQL'
    SELECT 'CREATE ROLE vss LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'vss') \gexec
    SELECT 'CREATE DATABASE vss OWNER vss' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'vss') \gexec
    SQL
  '';
in
{
  options.services.vss-server = {
    enable = mkEnableOption "vss-server, LDK's Versioned Storage Service, with signature auth and its own PostgreSQL";

    bindAddress = mkOption {
      type = types.strMatching "((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = "IPv4 address vss-server listens on.";
    };

    port = mkOption {
      type = types.port;
      default = 8080;
      description = "Port vss-server listens on; the endpoint is `http://<address>:<port>/vss`.";
    };

    logLevel = mkOption {
      type = types.enum [
        "error"
        "warn"
        "info"
        "debug"
        "trace"
      ];
      default = "info";
      description = "Log level for vss-server and every crate it links. A failed get, put or list appears only from `debug`, a failed delete only from `trace`; `debug` also logs each PostgreSQL statement with its parameters.";
    };

    firewall.interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Interfaces whose firewall admits `port`. Signature auth admits any key, so these are its gatekeeper.";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.vss-postgresql = {
      description = "PostgreSQL for vss-server";
      path = [ postgresql ];
      # Five whole cycles: three start phases and the stop, each up to the timeout, then the pause.
      startLimitIntervalSec = (4 * postgresTimeout + restartSec) * 5;
      startLimitBurst = 5;
      serviceConfig = hardening // {
        User = "vss-postgresql";
        StateDirectory = "vss-postgresql";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "vss-postgresql";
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
        ExecStart = "${postgresql}/bin/postgres -D ${dataDir} -c listen_addresses= -c unix_socket_directories=${socketDir}";
        ExecStartPost = ensureDatabase;
      };
    };

    systemd.services.vss-server = {
      description = "vss-server, LDK's Versioned Storage Service";
      wantedBy = [ "multi-user.target" ];
      startLimitIntervalSec = 60;
      startLimitBurst = 5;
      wants = [ "vss-postgresql.service" ];
      after = [ "vss-postgresql.service" ];
      environment = {
        VSS_BIND_ADDRESS = "${cfg.bindAddress}:${toString cfg.port}";
        VSS_PSQL_USERNAME = "vss";
        VSS_PSQL_PASSWORD = "";
        # Percent-encoded, as the URL host it becomes; `%%` escapes systemd's specifiers.
        VSS_PSQL_ADDRESS = builtins.replaceStrings [ "%" ] [ "%%" ] (lib.escapeURL socketDir);
        VSS_PSQL_DEFAULT_DB = "vss";
        VSS_PSQL_VSS_DB = "vss";
        VSS_LOG_LEVEL = cfg.logLevel;
        VSS_LOG_FILE = "/dev/null";
      };
      serviceConfig = hardening // {
        User = "vss";
        SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
        ExecStart = getExe package;
        # Not for PostgreSQL: its peer auth would see this uid as nobody.
        PrivateUsers = true;
        Restart = "on-failure";
        RestartSec = restartSec;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };
    };

    assertions = [
      {
        assertion = cfg.firewall.interfaces == [ ] || !onLoopback;
        message = "services.vss-server.firewall.interfaces opens a port vss-server does not listen on: set services.vss-server.bindAddress to an address those interfaces reach, such as 0.0.0.0.";
      }
      {
        assertion = onLoopback || config.networking.firewall.enable;
        message = "services.vss-server.bindAddress is beyond loopback while networking.firewall.enable is off, so nothing the module can see filters vss-server's port: enable the firewall or bind to 127.0.0.1.";
      }
    ];

    users = {
      users = genAttrs [ "vss" "vss-postgresql" ] (name: {
        isSystemUser = true;
        group = name;
      });
      groups = genAttrs [ "vss" "vss-postgresql" ] (_: { });
    };

    networking.firewall.interfaces = genAttrs cfg.firewall.interfaces (_: {
      allowedTCPPorts = [ cfg.port ];
    });
  };
}
