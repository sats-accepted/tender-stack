# Spec 03: Fulcrum, one Electrum server per network over services.lsp.bitcoind.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    any
    attrNames
    attrValues
    concatMap
    filterAttrs
    hasPrefix
    literalMD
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

  # Fulcrum's mainnet (50001) and testnet (60001, reused for mutinynet) TCP ports, and electrs' regtest, testnet4 and signet ports (a5e1bd6 src/config.rs:525-531).
  networks = {
    mainnet.port = 50001;
    mutinynet.port = 60001;
    regtest.port = 60401;
    testnet4.port = 40001;
    signet.port = 60601;
  };

  # The state directory, its /var/lib symlink, and where DynamicUser keeps it.
  stateDir = name: "fulcrum-${name}";
  privateDir = name: "/var/lib/private/${stateDir name}";

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  listener = import ../listener.nix lib;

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
        tcp = ${listener.unbracketedHostPort cfg.${name}}
        peering = false
      ''
      + optionalString (cfg.${name}.dbMem != null) ''
        db_mem = ${toString cfg.${name}.dbMem}
      ''
    );
in
{
  imports = [
    {
      options.services.lsp.fulcrum = mapAttrs (
        _: network:
        listener.options {
          bindAddress = "IPv4 or IPv6 address Fulcrum's Electrum TCP port listens on.";
          port = {
            default = network.port;
            description = "Port of Fulcrum's Electrum TCP listener, plain TCP without TLS.";
          };
          interfaces = "Interfaces whose firewall admits `port`. Electrum has no auth, so these are its gatekeeper.";
        }
      ) networks;
    }
  ];

  options.services.lsp.fulcrum = mapAttrs (name: _: {
    enable = mkEnableOption "Fulcrum, an Electrum server over services.lsp.bitcoind.${name}, which it enables with txindex";

    package = mkOption {
      type = types.package;
      default = config.services.lsp.internal.packages.fulcrum;
      defaultText = literalMD "this flake's `packages.fulcrum`, or `pkgs.fulcrum` when `services.lsp.useVersionLockedPkgs` is false";
      description = "Fulcrum for ${name}, run as its `bin/Fulcrum`. The default speaks Electrum protocol 1.6, the first with the package broadcast a client on zero-fee commitments needs. A build that does not know one of the keys the module writes ignores it, `peering = false` included.";
    };

    dbMem = mkOption {
      type = types.nullOr (
        types.addCheck types.int (mib: mib >= 50) // { description = "integer of at least 50"; }
      );
      default = null;
      example = 4096;
      description = "MiB of RocksDB cache, Fulcrum's `db_mem`. Unset, the sandbox hides the RAM size from Fulcrum and it takes its 512 MiB floor.";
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
          # Not getExe: a custom package need not set meta.mainProgram, and its pname may be lowercase.
          ExecStart = "${cfg.${name}.package}/bin/Fulcrum ${configFile name}";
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
      mapAttrsToList (name: _: listener.rules cfg.${name}) enabled
    );

    assertions = concatMap (
      name:
      listener.assertions {
        cfg = cfg.${name};
        firewallEnabled = config.networking.firewall.enable;
        path = "services.lsp.fulcrum.${name}";
        server = "Fulcrum";
      }
      ++ [
        {
          # DynamicUser keeps the first a symlink; a mount below the second escapes RequiresMountsFor.
          assertion =
            !(any (
              fs:
              let
                under = dir: fs.mountPoint == dir || hasPrefix "${dir}/" fs.mountPoint;
              in
              under "/var/lib/${stateDir name}" || hasPrefix "${privateDir name}/" fs.mountPoint
            ) (attrValues config.fileSystems));
          message = "services.lsp.fulcrum.${name}: fileSystems mounts /var/lib/${stateDir name}, ${privateDir name}'s contents, or a path below either: mount ${privateDir name} itself instead.";
        }
      ]
    ) (attrNames enabled);
  };
}
