# Spec 02: bitcoind, one instance per network on nixpkgs' services.bitcoind.
packages:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    attrNames
    concatMap
    concatStringsSep
    filterAttrs
    getExe'
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkForce
    mkOption
    nameValuePair
    optional
    optionals
    types
    ;

  cfg = config.services.lsp.bitcoind;
  hardening = import ../hardening.nix;
  notify = getExe' config.systemd.package "systemd-notify";

  networks = {
    mainnet = {
      package = packages.${pkgs.stdenv.hostPlatform.system}.bitcoind;
      rpcPort = 8332;
      args = [ ];
    };

    mutinynet = {
      package = packages.${pkgs.stdenv.hostPlatform.system}.bitcoind-mutinynet;
      rpcPort = 38332;
      args = [
        "-signet"
        "-signetchallenge=512102f7561d208dd9ae99bf497273e16f389bdbd6c4742ddb8e6b216e64fa2928ad8f51ae"
        "-signetblocktime=30"
        "-addnode=45.79.52.207:38333"
        "-dnsseed=0"
      ];
    };
  };

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  # The network's blocksDir, as a list of none or one.
  blocksDirs = name: optional (cfg.${name}.blocksDir != null) cfg.${name}.blocksDir;

  # A user absent from every -rpcwhitelist, the cookie's included, keeps every call.
  whitelists =
    users:
    optionals (users != { }) (
      [ "-rpcwhitelistdefault=0" ]
      ++ mapAttrsToList (user: u: "-rpcwhitelist=${user}:${concatStringsSep "," u.calls}") users
    );
in
{
  options.services.lsp.bitcoind = mapAttrs (name: network: {
    enable = mkEnableOption "bitcoind following ${name}, outbound peers only, RPC on loopback (Core's default)";

    blocksDir = mkOption {
      type = types.nullOr (
        types.pathWith {
          inStore = false;
          absolute = true;
        }
      );
      default = null;
      example = "/mnt/hdd/bitcoind";
      description = "Directory for the block and undo files, apart from the chain state and block index in the data directory: on a hard drive, say. It must exist and belong to the unit's user: nothing here creates it.";
    };

    txindex = mkOption {
      type = types.bool;
      default = false;
      description = "Index every transaction, for clients that fetch confirmed transactions by txid, as an Electrum server does.";
    };

    rest.enable = mkEnableOption "Core's REST interface on the RPC port; it takes no credentials, so whoever reaches the port reads it";

    rpc = {
      port = mkOption {
        type = types.port;
        default = network.rpcPort;
        readOnly = true;
        description = "Port bitcoind's RPC listens on, on 127.0.0.1 and ::1.";
      };

      cookieFile = mkOption {
        type = types.path;
        default = "/run/bitcoind-${name}/cookie";
        readOnly = true;
        description = "RPC auth cookie, rewritten at each start; only members of `rpc.group` can reach it.";
      };

      group = mkOption {
        type = types.str;
        default = "bitcoind-${name}-rpc";
        readOnly = true;
        description = "Group a local RPC client joins to read `rpc.cookieFile`.";
      };

      users = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              passwordHMAC = mkOption {
                type = types.strMatching "[0-9a-f]+\\$[0-9a-f]{64}";
                description = "`<salt>$<hmac>`, as Core's share/rpcauth/rpcauth.py prints it. It lands in the Nix store, so the password behind it must be long and random.";
              };
              calls = mkOption {
                type = types.nonEmptyListOf (types.strMatching "[a-z.]+");
                example = [ "getblockheader" ];
                description = "The RPCs the user may call, and the only ones.";
              };
            };
          }
        );
        default = { };
        description = "RPC users with a password, each limited to its `calls`, for a client outside `rpc.group`. The cookie keeps every call.";
      };
    };
  }) networks;

  config = {
    services.bitcoind = mapAttrs (name: network: {
      enable = true;
      inherit (network) package;
      rpc = {
        port = network.rpcPort;
        users = mapAttrs (_: u: { inherit (u) passwordHMAC; }) cfg.${name}.rpc.users;
      };
      extraCmdlineOptions =
        network.args
        ++ [
          "-listen=0"
          "-txindex=${if cfg.${name}.txindex then "1" else "0"}"
          "-rpccookiefile=${cfg.${name}.rpc.cookieFile}"
          # The directory gates the cookie: only rpc.group can enter it.
          "-rpccookieperms=all"
          "-startupnotify='${notify} --ready'"
          "-shutdownnotify='${notify} --stopping'"
        ]
        ++ map (dir: "-blocksdir=${dir}") (blocksDirs name)
        ++ optional cfg.${name}.rest.enable "-rest"
        ++ whitelists cfg.${name}.rpc.users;
    }) enabled;

    assertions = concatMap (
      name:
      map (user: {
        assertion = builtins.match "[A-Za-z0-9_-]+" user != null && user != "__cookie__";
        message = "services.lsp.bitcoind.${name}.rpc.users names ${user}: a name takes letters, digits, _ and - alone, and __cookie__ is the cookie's.";
      }) (attrNames cfg.${name}.rpc.users)
    ) (attrNames enabled);

    systemd.tmpfiles.rules = mapAttrsToList (
      name: _:
      "d ${dirOf cfg.${name}.rpc.cookieFile} 0750 ${
        config.services.bitcoind.${name}.user
      } ${cfg.${name}.rpc.group} - -"
    ) enabled;

    users.groups = mapAttrs' (name: _: nameValuePair cfg.${name}.rpc.group { }) enabled;

    systemd.services = mapAttrs' (
      name: _:
      nameValuePair "bitcoind-${name}" {
        unitConfig.RequiresMountsFor = blocksDirs name;
        # nixpkgs' unit sets these four already, as strings a bool would conflict with.
        # Its SystemCallFilter stays without ~@resources: bitcoind moves its block loader to SCHED_BATCH.
        serviceConfig =
          removeAttrs hardening [
            "MemoryDenyWriteExecute"
            "NoNewPrivileges"
            "PrivateDevices"
            "PrivateTmp"
          ]
          // {
            Type = "notify";
            # systemd-notify runs as bitcoind's child.
            NotifyAccess = "all";
            # Loading the block index can outlast any fixed timeout.
            TimeoutStartSec = "infinity";
            TimeoutStopSec = "10min";
            # Slow enough that systemd's start limit never stops the retries.
            RestartSec = "30s";

            PrivateUsers = true;
            ProtectSystem = mkForce "strict";
            ReadWritePaths = [
              config.services.bitcoind.${name}.dataDir
              (dirOf cfg.${name}.rpc.cookieFile)
            ]
            ++ blocksDirs name;
            RestrictAddressFamilies = [
              "AF_UNIX"
              "AF_INET"
              "AF_INET6"
            ];
          };
      }
    ) enabled;
  };
}
