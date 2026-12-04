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
    mkRenamedOptionModule
    types
    ;

  cfg = config.services.lsp.vss-server;
  listener = import ../listener.nix lib;
  package = packages.${pkgs.stdenv.hostPlatform.system}.vss-server;
  hardening = import ../hardening.nix;
  restartSec = 5;

  postgresql = import ../postgresql.nix { inherit lib pkgs hardening; };
  postgres = postgresql.cluster {
    name = "vss-postgresql";
    description = "PostgreSQL for vss-server";
    role = "vss";
    inherit restartSec;
    inherit (cfg) backup;
    backupOption = "services.lsp.vss-server.backup";
  };
in
{
  imports = [
    ../backups.nix
    # The name hosts used before services.lsp; setting it warns.
    (mkRenamedOptionModule [ "services" "vss-server" ] [ "services" "lsp" "vss-server" ])
    {
      options.services.lsp.vss-server = listener.options {
        bindAddress = "IPv4 address vss-server listens on.";
        port = {
          default = 8080;
          description = "Port vss-server listens on; the endpoint is `http://<address>:<port>/vss`.";
        };
        interfaces = "Interfaces whose firewall admits `port`. Signature auth admits any key, so these are its gatekeeper.";
      };
    }
  ];

  options.services.lsp.vss-server = {
    enable = mkEnableOption "vss-server, LDK's Versioned Storage Service, with signature auth and its own PostgreSQL";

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

    backup = postgresql.backupOptions "vss-postgresql";
  };

  config = mkIf cfg.enable {
    systemd.timers = postgres.timers;

    services.lsp.internal = {
      inherit (postgres) backupDirectories stateDirectories;
    };

    environment.systemPackages = postgres.packages;

    systemd.services = postgres.services // {
      vss-server = {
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
          VSS_PSQL_ADDRESS = builtins.replaceStrings [ "%" ] [ "%%" ] (lib.escapeURL postgres.socketDir);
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
    };

    assertions = listener.assertions {
      inherit cfg;
      firewallEnabled = config.networking.firewall.enable;
      path = "services.lsp.vss-server";
      server = "vss-server";
    };

    users = {
      users = genAttrs [ "vss" "vss-postgresql" ] (name: {
        isSystemUser = true;
        group = name;
      });
      groups = genAttrs [ "vss" "vss-postgresql" ] (_: { });
    };

    networking.firewall.interfaces = listener.rules cfg;
  };
}
