# Spec 03: Fulcrum, one Electrum server per network over services.lsp.bitcoind.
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
    filterAttrs
    genAttrs
    getExe
    hasPrefix
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkMerge
    mkOption
    nameValuePair
    types
    ;

  cfg = config.services.lsp.fulcrum;
  package = packages.${pkgs.stdenv.hostPlatform.system}.fulcrum;

  # Fulcrum's convention for testnet TCP, which it treats signet as.
  networks.mutinynet.port = 60001;

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  onLoopback = name: hasPrefix "127." cfg.${name}.bindAddress;

  configFile =
    name:
    let
      inherit (config.services.lsp.bitcoind.${name}) rpc;
    in
    pkgs.writeText "fulcrum-${name}.conf" ''
      datadir = /var/lib/fulcrum-${name}
      bitcoind = 127.0.0.1:${toString rpc.port}
      rpccookie = ${rpc.cookieFile}
      tcp = ${cfg.${name}.bindAddress}:${toString cfg.${name}.port}
      peering = false
    '';
in
{
  options.services.lsp.fulcrum = mapAttrs (name: network: {
    enable = mkEnableOption "Fulcrum, an Electrum server over services.lsp.bitcoind.${name}, which it enables with txindex";

    bindAddress = mkOption {
      type = types.strMatching "((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = "IPv4 address Fulcrum's Electrum TCP port listens on.";
    };

    port = mkOption {
      type = types.port;
      default = network.port;
      description = "Port of Fulcrum's Electrum TCP listener, plain TCP without TLS.";
    };

    firewall.interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Interfaces whose firewall admits `port`. Electrum has no auth, so these are its gatekeeper.";
    };
  }) networks;

  config = {
    services.lsp.bitcoind = mapAttrs (_: _: {
      enable = true;
      txindex = true;
    }) enabled;

    systemd.services = mapAttrs' (
      name: _:
      nameValuePair "fulcrum-${name}" {
        description = "Fulcrum, an Electrum server over bitcoind-${name}";
        wantedBy = [ "multi-user.target" ];
        wants = [ "bitcoind-${name}.service" ];
        after = [ "bitcoind-${name}.service" ];
        serviceConfig = {
          ExecStart = "${getExe package} ${configFile name}";
          DynamicUser = true;
          SupplementaryGroups = [ config.services.lsp.bitcoind.${name}.rpc.group ];
          StateDirectory = "fulcrum-${name}";
          StateDirectoryMode = "0700";
          Restart = "on-failure";
          RestartSec = "30s";

          CapabilityBoundingSet = "";
          LockPersonality = true;
          MemoryDenyWriteExecute = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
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
          ProtectSystem = "strict";
          RemoveIPC = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
            "~@resources"
          ];
          UMask = "0077";
        };
      }
    ) enabled;

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (
        name: _:
        genAttrs cfg.${name}.firewall.interfaces (_: {
          allowedTCPPorts = [ cfg.${name}.port ];
        })
      ) enabled
    );

    assertions = concatMap (name: [
      {
        assertion = cfg.${name}.firewall.interfaces == [ ] || !onLoopback name;
        message = "services.lsp.fulcrum.${name}.firewall.interfaces opens a port Fulcrum does not listen on: set services.lsp.fulcrum.${name}.bindAddress to an address those interfaces reach, such as 0.0.0.0.";
      }
      {
        assertion = onLoopback name || config.networking.firewall.enable;
        message = "services.lsp.fulcrum.${name}.bindAddress is beyond loopback while networking.firewall.enable is off, so nothing the module can see filters Fulcrum's port: enable the firewall or bind to 127.0.0.1.";
      }
    ]) (attrNames enabled);
  };
}
