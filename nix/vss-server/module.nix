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
  onLoopback = lib.hasPrefix "127." cfg.bindAddress;
  package = packages.${pkgs.stdenv.hostPlatform.system}.vss-server;
  hardening = import ../hardening.nix;
  restartSec = 5;

  postgres = import ../postgresql.nix { inherit pkgs hardening; } {
    name = "vss-postgresql";
    description = "PostgreSQL for vss-server";
    role = "vss";
    inherit restartSec;
  };
in
{
  # The name hosts used before services.lsp; setting it warns.
  imports = [ (mkRenamedOptionModule [ "services" "vss-server" ] [ "services" "lsp" "vss-server" ]) ];

  options.services.lsp.vss-server = {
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
    systemd.services.vss-postgresql = postgres.service;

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

    assertions = [
      {
        assertion = cfg.firewall.interfaces == [ ] || !onLoopback;
        message = "services.lsp.vss-server.firewall.interfaces opens a port vss-server does not listen on: set services.lsp.vss-server.bindAddress to an address those interfaces reach, such as 0.0.0.0.";
      }
      {
        assertion = onLoopback || config.networking.firewall.enable;
        message = "services.lsp.vss-server.bindAddress is beyond loopback while networking.firewall.enable is off, so nothing the module can see filters vss-server's port: enable the firewall or bind to 127.0.0.1.";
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
