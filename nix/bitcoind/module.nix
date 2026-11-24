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
    mkEnableOption
    mkForce
    nameValuePair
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
  options.services.lsp.bitcoind = mapAttrs (name: _: {
    enable = mkEnableOption "bitcoind following ${name}, outbound peers only, RPC on loopback (Core's default)";
  }) networks;

  config = {
    services.bitcoind = mapAttrs (_: network: {
      enable = true;
      inherit (network) package;
      rpc.port = network.rpcPort;
      extraCmdlineOptions = network.args ++ [
        "-listen=0"
        "-startupnotify='${notify} --ready'"
        "-shutdownnotify='${notify} --stopping'"
      ];
    }) enabled;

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
          ReadWritePaths = [ config.services.bitcoind.${name}.dataDir ];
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
