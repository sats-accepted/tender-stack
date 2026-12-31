# Spec: specs/architecture.md: VSS, one vss-server instance per network with its own PostgreSQL.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    attrNames
    attrValues
    concatMap
    filterAttrs
    genAttrs
    literalMD
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    mkRemovedOptionModule
    nameValuePair
    optionalAttrs
    types
    ;

  cfg = config.services.tender-stack.vss-server;
  listener = import ../listener.nix lib;
  hardening = import ../hardening.nix;
  restartSec = 5;

  networks = {
    mainnet = 8080;
    regtest = 18080;
    mutinynet = 38080;
    testnet4 = 48080;
    signet = 58080;
  };

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;

  # With the jwt feature, this key switches vss-server from signatures to JWT (specs/architecture.md).
  jwtKey = "VSS_JWT_RSA_PEM";
  mentions = values: lib.any (v: lib.hasInfix jwtKey (toString v)) (lib.toList values);
  # NixOS drops a null value from the unit (nixos/lib/systemd-lib.nix:792-797, nixpkgs 3457b69a).
  sets = env: env.${jwtKey} or null != null;
  jwtRoutes =
    name:
    let
      unitName = "vss-server-${name}";
      unit = config.systemd.services.${unitName};
    in
    {
      "systemd.services.${unitName}.environment" = sets unit.environment;
      "systemd.globalEnvironment" =
        sets config.systemd.globalEnvironment
        && sets (config.systemd.globalEnvironment // unit.environment);
      "systemd.settings.Manager.DefaultEnvironment" = mentions (
        config.systemd.settings.Manager.DefaultEnvironment or [ ]
      );
      "systemd.services.${unitName}.serviceConfig.Environment" = mentions (
        unit.serviceConfig.Environment or [ ]
      );
      "systemd.services.${unitName}.serviceConfig.PassEnvironment" = mentions (
        unit.serviceConfig.PassEnvironment or [ ]
      );
      "systemd.services.${unitName}.serviceConfig.EnvironmentFile" =
        lib.toList (unit.serviceConfig.EnvironmentFile or [ ]) != [ ];
    };

  postgresql = import ../postgresql.nix {
    inherit lib pkgs hardening;
    inaccessiblePaths = config.services.tender-stack.internal.localResolverPaths;
  };

  postgres = mapAttrs (
    name: _:
    postgresql.cluster {
      name = "vss-${name}-postgresql";
      description = "PostgreSQL for vss-server-${name}";
      role = "vss-${name}";
      # Unquoted CREATE DATABASE in impls/src/postgres_store.rs:455 rejects hyphens.
      database = "vss_${name}";
      cliName = "psql-vss-${name}";
      legacyStateDir = "/var/lib/vss-postgresql";
      inherit restartSec;
      inherit (cfg.${name}) backup;
      backupOption = "services.tender-stack.vss-server.${name}.backup";
    }
  ) enabled;

  users = concatMap (name: [
    "vss-${name}"
    "vss-${name}-postgresql"
  ]) (attrNames enabled);
in
{
  imports = [
    ../backups.nix
    ../resolver-mask.nix
    (mkRemovedOptionModule [ "services" "vss-server" ]
      "Use services.tender-stack.vss-server.<network> (mainnet, regtest, mutinynet, testnet4, or signet) instead; see specs/architecture.md for migrating an existing cluster."
    )
    {
      options.services.tender-stack.vss-server = mapAttrs (
        name: defaultPort:
        listener.options {
          bindAddress = "IPv4 or IPv6 address vss-server for ${name} listens on.";
          port = {
            default = defaultPort;
            description = "Port vss-server for ${name} listens on; the endpoint is `http://<address>:<port>/vss`.";
          };
          interfaces = "Interfaces whose firewall admits `port` for ${name}. Signature auth admits any key, so these are its gatekeeper.";
        }
      ) networks;
    }
  ];

  options.services.tender-stack.vss-server = mapAttrs (name: _: {
    enable = mkEnableOption "vss-server for ${name}, LDK's Versioned Storage Service, with signature auth and its own PostgreSQL";

    package = mkOption {
      type = types.package;
      default = config.services.tender-stack.internal.packages.vss-server;
      defaultText = literalMD "this flake's `packages.vss-server`, or built from `pkgs` when `services.tender-stack.useVersionLockedPkgs` is false";
      description = "vss-server for ${name}, run as its `bin/vss-server`. The default is this flake's fork, built with the `sigs` feature alone. Evaluation fails for a package that does not declare `passthru.tender-stack.signatureAuth`, the claim that it is built with `sigs`: under `--cfg noop_authorizer` a build without it and without a JWT key serves every request unauthenticated. A build with `jwt` too keeps signatures while no `VSS_JWT_RSA_PEM` reaches the unit, which evaluation checks.";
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
      description = "Log level for vss-server (${name}) and every crate it links. A failed get, put, list or store-level lease request appears only from `debug` (request-validation errors on lease routes are not logged), a failed delete only from `trace`; `debug` also logs each PostgreSQL statement with its parameters.";
    };

    maxRequestBodySize = mkOption {
      # The fork rejects values above 1 GiB (server/src/vss_service.rs:28,43-52).
      type = types.nullOr (types.ints.between 1 1073741824);
      default = null;
      description = "Maximum HTTP request body size in bytes (`VSS_MAX_REQUEST_BODY_SIZE`), from 1 to 1073741824 (1 GiB). Null leaves the variable unset, using the fork's 1 GiB default.";
    };

    backup = postgresql.backupOptions "vss-${name}-postgresql";

    acknowledgeNoBackup = mkOption {
      type = types.bool;
      default = false;
      description = "Acknowledge running `vss-server` on mainnet without PostgreSQL backups enabled. Losing a mainnet VSS database loses every client's encrypted Lightning state; leave false and enable `backup.enable = true` in production.";
    };
  }) networks;

  config = {
    systemd.timers = mkMerge (map (p: p.timers) (attrValues postgres));

    services.tender-stack.internal = {
      maskLocalResolvers = mkIf (enabled != { }) true;
      backupDirectories = mkMerge (map (p: p.backupDirectories) (attrValues postgres));
      stateDirectories = concatMap (p: p.stateDirectories) (attrValues postgres);
    };

    environment.systemPackages = concatMap (p: p.packages) (attrValues postgres);

    systemd.services = mkMerge [
      (mkMerge (map (p: p.services) (attrValues postgres)))

      (mapAttrs' (
        name: _:
        let
          c = cfg.${name};
          unit = "vss-server-${name}";
          user = "vss-${name}";
          pgUnit = "vss-${name}-postgresql.service";
          dbName = "vss_${name}";
        in
        nameValuePair unit {
          description = "vss-server for ${name}, LDK's Versioned Storage Service";
          wantedBy = [ "multi-user.target" ];
          startLimitIntervalSec = 60;
          startLimitBurst = 5;
          wants = [ pgUnit ];
          after = [ pgUnit ];
          environment = {
            VSS_BIND_ADDRESS = listener.hostPort c;
            VSS_PSQL_USERNAME = user;
            VSS_PSQL_PASSWORD = "";
            # Percent-encoded, as the URL host it becomes; `%%` escapes systemd's specifiers.
            VSS_PSQL_ADDRESS = builtins.replaceStrings [ "%" ] [ "%%" ] (
              lib.escapeURL postgres.${name}.socketDir
            );
            VSS_PSQL_DEFAULT_DB = dbName;
            VSS_PSQL_VSS_DB = dbName;
            VSS_LOG_LEVEL = c.logLevel;
            VSS_LOG_FILE = "/dev/null";
          }
          // optionalAttrs (c.maxRequestBodySize != null) {
            VSS_MAX_REQUEST_BODY_SIZE = toString c.maxRequestBodySize;
          };
          serviceConfig = hardening // {
            User = user;
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
            ExecStart = "${c.package}/bin/vss-server";
            # Not for PostgreSQL: its peer auth would see this uid as nobody.
            PrivateUsers = true;
            Restart = "on-failure";
            RestartSec = restartSec;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            InaccessiblePaths = config.services.tender-stack.internal.localResolverPaths;
          };
        }
      ) enabled)
    ];

    assertions =
      concatMap (
        name:
        let
          c = cfg.${name};
        in
        listener.assertions {
          cfg = c;
          firewallEnabled = config.networking.firewall.enable;
          path = "services.tender-stack.vss-server.${name}";
          server = "vss-server-${name}";
        }
        ++ [
          {
            assertion = c.package.tender-stack.signatureAuth or false == true;
            message = "services.tender-stack.vss-server.${name}.package does not declare passthru.tender-stack.signatureAuth = true, and a build without sigs either exits or, under --cfg noop_authorizer, serves every client's store without auth: use packages.vss-server, or a build with sigs that declares it.";
          }
          {
            assertion = name != "mainnet" || c.backup.enable || c.acknowledgeNoBackup;
            message = "services.tender-stack.vss-server.mainnet.backup.enable is false on mainnet: losing a mainnet VSS database loses every client's encrypted Lightning state. Enable services.tender-stack.vss-server.mainnet.backup.enable = true with backup.directory (or S3 settings), or, if you use the walletBackend profile, set services.tender-stack.profiles.walletBackend.backupDir; set services.tender-stack.vss-server.mainnet.acknowledgeNoBackup = true only for disposable test setups.";
          }
          {
            assertion = !c.backup.enable || !c.acknowledgeNoBackup;
            message = "services.tender-stack.vss-server.${name}.acknowledgeNoBackup = true cannot be combined with backup.enable = true (leaving acknowledgeNoBackup on would silently disable the mainnet backup guard if backups are later turned off): unset acknowledgeNoBackup to keep backups guarded, or turn backup.enable off only for a disposable setup.";
          }
        ]
        ++ mapAttrsToList (route: sets: {
          assertion = !sets;
          message = "${route} can set ${jwtKey}, which switches a vss-server built with jwt from signature auth to JWT: remove it.";
        }) (jwtRoutes name)
      ) (attrNames enabled)
      ++ concatMap (p: p.assertions) (attrValues postgres);

    users = {
      users = genAttrs users (name: {
        isSystemUser = true;
        group = name;
      });
      groups = genAttrs users (_: { });
    };

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (name: _: listener.rules cfg.${name}) enabled
    );
  };
}
