# Spec: specs/architecture.md: Fulcrum, one Electrum server per network over services.tender-stack.bitcoind.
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
    escapeShellArg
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
    optionalAttrs
    optionals
    optionalString
    types
    ;

  cfg = config.services.tender-stack.fulcrum;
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
  localEnabled = filterAttrs (name: _: cfg.${name}.bitcoind.remote == null) enabled;
  address = import ../address.nix lib;
  listener = import ../listener.nix lib;
  remoteBitcoind = import ../remote-bitcoind.nix lib;

  configFile =
    name:
    let
      c = cfg.${name};
      remote = c.bitcoind.remote;
      bitcoindAddr =
        if remote != null then
          address.formatUnbracketedHostPort remote.address remote.port
        else
          "127.0.0.1:${toString config.services.tender-stack.bitcoind.${name}.rpc.port}";
    in
    pkgs.writeText "fulcrum-${name}.conf" (
      ''
        datadir = /var/lib/${stateDir name}
        bitcoind = ${bitcoindAddr}
        tcp = ${listener.unbracketedHostPort c}
        peering = false
      ''
      + optionalString (remote == null) ''
        rpccookie = ${config.services.tender-stack.bitcoind.${name}.rpc.cookieFile}
      ''
      + optionalString (c.dbMem != null) ''
        db_mem = ${toString c.dbMem}
      ''
    );

  # Fulcrum reads RPCUSER and RPCPASSWORD when rpccookie, rpcuser, and rpcpassword are omitted (v2.1.4 src/App.cpp:910-918).
  remoteStart =
    name:
    let
      c = cfg.${name};
    in
    pkgs.writeShellScript "fulcrum-${name}-start" ''
      set -euo pipefail
      RPCPASSWORD=$(< "$CREDENTIALS_DIRECTORY/rpc-password")
      if [ -z "$RPCPASSWORD" ]; then
        echo "fulcrum-${name}: rpc-password credential is empty" >&2
        exit 1
      fi
      RPCUSER=${escapeShellArg c.bitcoind.remote.user}
      export RPCUSER RPCPASSWORD
      exec ${c.package}/bin/Fulcrum ${configFile name}
    '';
in
{
  imports = [
    ../backups.nix
    {
      options.services.tender-stack.fulcrum = mapAttrs (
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

  options.services.tender-stack.fulcrum = mapAttrs (name: _: {
    enable = mkEnableOption "Fulcrum, an Electrum server over services.tender-stack.bitcoind.${name} (enabled with txindex when `bitcoind.remote` is unset)";

    package = mkOption {
      type = types.package;
      default = config.services.tender-stack.internal.packages.fulcrum;
      defaultText = literalMD "this flake's `packages.fulcrum`, or `pkgs.fulcrum` when `services.tender-stack.useVersionLockedPkgs` is false";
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

    bitcoind.remote = remoteBitcoind.option {
      withUser = true;
      withPasswordFile = true;
      description = "Connect to a remote unpruned txindex bitcoind over HTTP Basic Auth JSON-RPC instead of enabling local `services.tender-stack.bitcoind.${name}`.";
    };
  }) networks;

  config = {
    services.tender-stack.bitcoind = mapAttrs (_: _: {
      enable = true;
      txindex = true;
    }) localEnabled;

    systemd.services = mapAttrs' (
      name: _:
      let
        c = cfg.${name};
        isRemote = c.bitcoind.remote != null;
      in
      nameValuePair "fulcrum-${name}" {
        description = "Fulcrum, an Electrum server over ${
          if isRemote then "remote bitcoind (${name})" else "bitcoind-${name}"
        }";
        wantedBy = [ "multi-user.target" ];
        wants = optionals (!isRemote) [ "bitcoind-${name}.service" ];
        after = optionals (!isRemote) [ "bitcoind-${name}.service" ];
        # StateDirectory's own mount dependency covers the /var/lib symlink, not the directory behind it.
        unitConfig.RequiresMountsFor = [ (privateDir name) ];
        serviceConfig =
          hardening
          // {
            # Not getExe: a custom package need not set meta.mainProgram, and its pname may be lowercase.
            ExecStart = if isRemote then remoteStart name else "${c.package}/bin/Fulcrum ${configFile name}";
            DynamicUser = true;
            SupplementaryGroups = optionals (!isRemote) [
              config.services.tender-stack.bitcoind.${name}.rpc.group
            ];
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
          }
          // optionalAttrs isRemote {
            LoadCredential = "rpc-password:${c.bitcoind.remote.passwordFile}";
          };
      }
    ) enabled;

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (name: _: listener.rules cfg.${name}) enabled
    );

    services.tender-stack.internal.stateDirectories = concatMap (name: [
      "/var/lib/${stateDir name}"
      (privateDir name)
    ]) (attrNames enabled);

    assertions = concatMap (
      name:
      listener.assertions {
        cfg = cfg.${name};
        firewallEnabled = config.networking.firewall.enable;
        path = "services.tender-stack.fulcrum.${name}";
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
          message = "services.tender-stack.fulcrum.${name}: fileSystems mounts /var/lib/${stateDir name}, ${privateDir name}'s contents, or a path below either: mount ${privateDir name} itself instead.";
        }
      ]
    ) (attrNames enabled);
  };
}
