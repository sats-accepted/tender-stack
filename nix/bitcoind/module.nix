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
    filterAttrs
    getExe'
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkForce
    mkOption
    nameValuePair
    types
    ;

  cfg = config.services.lsp.bitcoind;
  notify = getExe' config.systemd.package "systemd-notify";

  networks = {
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
in
{
  options.services.lsp.bitcoind = mapAttrs (name: network: {
    enable = mkEnableOption "bitcoind following ${name}, outbound peers only, RPC on loopback (Core's default)";

    txindex = mkOption {
      type = types.bool;
      default = false;
      description = "Index every transaction, for clients that fetch confirmed transactions by txid, as an Electrum server does.";
    };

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
    };
  }) networks;

  config = {
    services.bitcoind = mapAttrs (name: network: {
      enable = true;
      inherit (network) package;
      rpc.port = network.rpcPort;
      extraCmdlineOptions = network.args ++ [
        "-listen=0"
        "-txindex=${if cfg.${name}.txindex then "1" else "0"}"
        "-rpccookiefile=${cfg.${name}.rpc.cookieFile}"
        # The directory gates the cookie: only rpc.group can enter it.
        "-rpccookieperms=all"
        "-startupnotify='${notify} --ready'"
        "-shutdownnotify='${notify} --stopping'"
      ];
    }) enabled;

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
        serviceConfig = {
          Type = "notify";
          # systemd-notify runs as bitcoind's child.
          NotifyAccess = "all";
          # Loading the block index can outlast any fixed timeout.
          TimeoutStartSec = "infinity";
          TimeoutStopSec = "10min";
          # Slow enough that systemd's start limit never stops the retries.
          RestartSec = "30s";

          CapabilityBoundingSet = "";
          LockPersonality = true;
          PrivateUsers = true;
          ProcSubset = "pid";
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          ProtectSystem = mkForce "strict";
          ReadWritePaths = [
            config.services.bitcoind.${name}.dataDir
            (dirOf cfg.${name}.rpc.cookieFile)
          ];
          RemoveIPC = true;
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          # Not ~@resources: bitcoind moves its block loader to SCHED_BATCH.
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
          UMask = "0077";
        };
      }
    ) enabled;
  };
}
