# Spec 01: VSS, the vss-server module and its own PostgreSQL.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    genAttrs
    literalMD
    mkEnableOption
    mkIf
    mkOption
    mkRenamedOptionModule
    types
    ;

  cfg = config.services.lsp.vss-server;
  listener = import ../listener.nix lib;
  hardening = import ../hardening.nix;
  restartSec = 5;

  # With the jwt feature, this key switches vss-server from signatures to JWT (spec 01).
  jwtKey = "VSS_JWT_RSA_PEM";
  unit = config.systemd.services.vss-server;
  mentions = values: lib.any (v: lib.hasInfix jwtKey (toString v)) (lib.toList values);
  # NixOS drops a null value from the unit (nixos/lib/systemd-lib.nix:792-797, nixpkgs 3457b69a).
  sets = env: env.${jwtKey} or null != null;
  jwtRoutes = {
    "systemd.services.vss-server.environment" = sets unit.environment;
    "systemd.globalEnvironment" =
      sets config.systemd.globalEnvironment
      && sets (config.systemd.globalEnvironment // unit.environment);
    "systemd.settings.Manager.DefaultEnvironment" = mentions (
      config.systemd.settings.Manager.DefaultEnvironment or [ ]
    );
    "systemd.services.vss-server.serviceConfig.Environment" = mentions (
      unit.serviceConfig.Environment or [ ]
    );
    "systemd.services.vss-server.serviceConfig.PassEnvironment" = mentions (
      unit.serviceConfig.PassEnvironment or [ ]
    );
    "systemd.services.vss-server.serviceConfig.EnvironmentFile" =
      lib.toList (unit.serviceConfig.EnvironmentFile or [ ]) != [ ];
  };

  postgresql = import ../postgresql.nix {
    inherit lib pkgs hardening;
    inaccessiblePaths = config.services.lsp.internal.localResolverPaths;
  };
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
    ../resolver-mask.nix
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

    package = mkOption {
      type = types.package;
      default = config.services.lsp.internal.packages.vss-server;
      defaultText = literalMD "this flake's `packages.vss-server`, or built from `pkgs` when `services.lsp.useVersionLockedPkgs` is false";
      description = "vss-server, run as its `bin/vss-server`. The default is upstream's, built with the `sigs` feature alone. Evaluation fails for a package that does not declare `passthru.lsp.signatureAuth`, the claim that it is built with `sigs`: under `--cfg noop_authorizer` a build without it and without a JWT key serves every request unauthenticated. A build with `jwt` too keeps signatures while no `VSS_JWT_RSA_PEM` reaches the unit, which evaluation checks.";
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

    backup = postgresql.backupOptions "vss-postgresql";
  };

  config = mkIf cfg.enable {
    systemd.timers = postgres.timers;

    services.lsp.internal = {
      maskLocalResolvers = true;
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
          ExecStart = "${cfg.package}/bin/vss-server";
          # Not for PostgreSQL: its peer auth would see this uid as nobody.
          PrivateUsers = true;
          Restart = "on-failure";
          RestartSec = restartSec;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          InaccessiblePaths = config.services.lsp.internal.localResolverPaths;
        };
      };
    };

    assertions =
      listener.assertions {
        inherit cfg;
        firewallEnabled = config.networking.firewall.enable;
        path = "services.lsp.vss-server";
        server = "vss-server";
      }
      ++ [
        {
          assertion = cfg.package.lsp.signatureAuth or false == true;
          message = "services.lsp.vss-server.package does not declare passthru.lsp.signatureAuth = true, and a build without sigs either exits or, under --cfg noop_authorizer, serves every client's store without auth: use packages.vss-server, or a build with sigs that declares it.";
        }
      ]
      ++ lib.mapAttrsToList (route: sets: {
        assertion = !sets;
        message = "${route} can set ${jwtKey}, which switches a vss-server built with jwt from signature auth to JWT: remove it.";
      }) jwtRoutes;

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
