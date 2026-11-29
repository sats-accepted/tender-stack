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
    optionalString
    types
    ;

  cfg = config.services.lsp.fulcrum;
  hardening = import ../hardening.nix;
  package = packages.${pkgs.stdenv.hostPlatform.system}.fulcrum;

  # Fulcrum's mainnet and testnet TCP ports (it treats signet as testnet), and electrs' regtest port.
  networks = {
    mainnet.port = 50001;
    mutinynet.port = 60001;
    regtest.port = 60401;
  };

  # The state directory, its /var/lib symlink, and where DynamicUser keeps it.
  stateDir = name: "fulcrum-${name}";
  privateDir = name: "/var/lib/private/${stateDir name}";

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  onLoopback = name: hasPrefix "127." cfg.${name}.bindAddress;

  configFile =
    name:
    let
      inherit (config.services.lsp.bitcoind.${name}) rpc;
    in
    pkgs.writeText "fulcrum-${name}.conf" (
      ''
        datadir = /var/lib/${stateDir name}
        bitcoind = 127.0.0.1:${toString rpc.port}
        rpccookie = ${rpc.cookieFile}
        tcp = ${cfg.${name}.bindAddress}:${toString cfg.${name}.port}
        peering = false
      ''
      + optionalString (cfg.${name}.dbMem != null) ''
        db_mem = ${toString cfg.${name}.dbMem}
      ''
    );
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

    dbMem = mkOption {
      type = types.nullOr (
        types.addCheck types.int (mib: mib >= 50) // { description = "integer of at least 50"; }
      );
      default = null;
      example = 4096;
      description = "MiB of RocksDB cache, Fulcrum's `db_mem`. Unset, the sandbox hides the RAM size from Fulcrum and it takes its 512 MiB floor.";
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
        # StateDirectory's own mount dependency covers the /var/lib symlink, not the directory behind it.
        unitConfig.RequiresMountsFor = [ (privateDir name) ];
        serviceConfig = hardening // {
          ExecStart = "${getExe package} ${configFile name}";
          DynamicUser = true;
          SupplementaryGroups = [ config.services.lsp.bitcoind.${name}.rpc.group ];
          StateDirectory = stateDir name;
          StateDirectoryMode = "0700";
          Restart = "on-failure";
          RestartSec = "30s";

          PrivateUsers = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
          ];
          SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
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
      {
        # DynamicUser keeps that path a symlink into /var/lib/private.
        assertion = !(config.fileSystems ? "/var/lib/${stateDir name}");
        message = "services.lsp.fulcrum.${name}: fileSystems mounts /var/lib/${stateDir name}, which systemd keeps as a symlink: mount ${privateDir name} instead.";
      }
    ]) (attrNames enabled);
  };
}
