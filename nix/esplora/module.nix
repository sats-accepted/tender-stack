# Spec: specs/architecture.md: Esplora, one Blockstream electrs per network over services.tender-stack.bitcoind's RPC.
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
    concatStringsSep
    escapeShellArg
    filter
    filterAttrs
    hasPrefix
    head
    literalMD
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkMerge
    mkOption
    nameValuePair
    optional
    optionalAttrs
    optionals
    optionalString
    types
    ;

  cfg = config.services.tender-stack.esplora;
  hardening = import ../hardening.nix;

  # electrs' --network and HTTP port (a5e1bd6 src/config.rs:542-552); signet moves from 3003 to 3005 because mutinynet holds 3003.
  networks = {
    mainnet = {
      electrsNetwork = "mainnet";
      port = 3000;
    };
    mutinynet = {
      electrsNetwork = "signet";
      port = 3003;
    };
    regtest = {
      electrsNetwork = "regtest";
      port = 3002;
    };
    testnet4 = {
      electrsNetwork = "testnet4";
      port = 3004;
    };
    signet = {
      electrsNetwork = "signet";
      port = 3005;
    };
  };

  stateDir = name: "esplora-${name}";
  privateDir = name: "/var/lib/private/${stateDir name}";
  mode = name: if cfg.${name}.lightMode then "light" else "full";

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  localEnabled = filterAttrs (name: _: cfg.${name}.bitcoind.remote == null) enabled;
  address = import ../address.nix lib;
  listener = import ../listener.nix lib;
  remoteBitcoind = import ../remote-bitcoind.nix lib;

  # electrs reads the cookie only at <daemon-dir>/.cookie, below a subdirectory named for any network but mainnet (a5e1bd6 src/config.rs:709-724, 894-939).
  cookieLink =
    name: network:
    pkgs.writeShellScript "esplora-${name}-cookie" ''
      dir=$RUNTIME_DIRECTORY${
        optionalString (network.electrsNetwork != "mainnet") "/${network.electrsNetwork}"
      }
      mkdir -p "$dir"
      ln -sfn ${config.services.tender-stack.bitcoind.${name}.rpc.cookieFile} "$dir/.cookie"
    '';

  # electrs reads .cookie verbatim via fs::read (a5e1bd6 src/config.rs:931-938); omit trailing newline.
  remoteCookie =
    name: network:
    let
      remote = cfg.${name}.bitcoind.remote;
    in
    pkgs.writeShellScript "esplora-${name}-remote-cookie" ''
      set -euo pipefail
      umask 077
      password=$(< "$CREDENTIALS_DIRECTORY/rpc-password")
      if [ -z "$password" ]; then
        echo "esplora-${name}: rpc-password credential is empty" >&2
        exit 1
      fi
      dir="$RUNTIME_DIRECTORY"${
        optionalString (network.electrsNetwork != "mainnet") "/${network.electrsNetwork}"
      }
      mkdir -p "$dir"
      printf '%s:%s' ${escapeShellArg remote.user} "$password" > "$dir/.cookie.new"
      mv -fT "$dir/.cookie.new" "$dir/.cookie"
    '';

  args =
    name: network:
    let
      c = cfg.${name};
      rpcAddr =
        if c.bitcoind.remote != null then
          address.formatHostPort c.bitcoind.remote.address c.bitcoind.remote.port
        else
          "127.0.0.1:${toString config.services.tender-stack.bitcoind.${name}.rpc.port}";
    in
    [
      "--network=${network.electrsNetwork}"
      # electrs reads blk*.dat with default signet's magic alone (a5e1bd6 src/chain.rs:49-51), and mutinynet's differs.
      "--jsonrpc-import"
      "--daemon-dir=/run/${stateDir name}"
      "--daemon-rpc-addr=${rpcAddr}"
      # Below Core's 30 s -rpcservertimeout (v32.1 src/httpserver.h:42): a socket bitcoind closed costs a request 3 s (a5e1bd6 src/daemon.rs:1415-1419).
      "--daemon-rpc-conn-max-age=20"
      "--db-dir=/var/lib/${stateDir name}/${mode name}"
      "--http-addr=${listener.hostPort c}"
      # Both always start (a5e1bd6 src/bin/electrs.rs:67,181-188); port 0 keeps unused ones off known ports.
      "--electrum-rpc-addr=127.0.0.1:0"
      "--monitoring-addr=127.0.0.1:${if c.monitoringPort != null then toString c.monitoringPort else "0"}"
    ]
    ++ optional c.lightMode "--lightmode"
    ++ optional (c.dbBlockCacheMb != null) "--db-block-cache-mb=${toString c.dbBlockCacheMb}"
    ++ optional (
      c.dbWriteBufferSizeMb != null
    ) "--db-write-buffer-size-mb=${toString c.dbWriteBufferSizeMb}"
    ++ optional (c.dbParallelism != null) "--db-parallelism=${toString c.dbParallelism}"
    ++ optional c.cacheIndexFilterBlocks "--cache-index-filter-blocks"
    ++ optional (
      c.initialSyncBatchSize != null
    ) "--initial-sync-batch-size=${toString c.initialSyncBatchSize}";
in
{
  imports = [
    ../backups.nix
    {
      options.services.tender-stack.esplora = mapAttrs (
        _: network:
        listener.options {
          bindAddress = "IPv4 or IPv6 address electrs' Esplora HTTP port listens on.";
          port = {
            default = network.port;
            description = "Port of electrs' Esplora REST API, plain HTTP without TLS.";
          };
          interfaces = "Interfaces whose firewall admits `port`. The API has no auth, so these are its gatekeeper.";
        }
      ) networks;
    }
  ];

  options.services.tender-stack.esplora = mapAttrs (name: _: {
    enable = mkEnableOption "Blockstream's electrs, an Esplora server over services.tender-stack.bitcoind.${name} (enabled automatically when `bitcoind.remote` is unset)";

    package = mkOption {
      type = types.package;
      default = config.services.tender-stack.internal.packages.blockstream-electrs;
      defaultText = literalMD "this flake's `packages.blockstream-electrs`";
      description = "electrs for ${name}, run as its `bin/electrs`. The default is Blockstream's new-index, linked against the RocksDB its crate was built for; its script history pages hold at most 25 confirmed entries after the mempool's, as ldk-node's wallet sync expects.";
    };

    lightMode = mkOption {
      type = types.bool;
      default = true;
      description = "Run electrs' `--lightmode`: about half the disk, with raw transactions and block metadata fetched from bitcoind on demand. Each mode keeps its index in its own directory under the state directory, so a switch builds a new index from the start beside the old one, which stays until deleted by hand.";
    };

    monitoringPort = mkOption {
      # electrs runs unprivileged, so it cannot bind below 1024.
      type = types.nullOr (types.ints.between 1024 65535);
      default = null;
      description = "Loopback TCP port (`127.0.0.1:<port>`) for electrs' Prometheus metrics listener. Never opened in the firewall. When `null`, binds an ephemeral port (`127.0.0.1:0`).";
    };

    dbBlockCacheMb = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "RocksDB shared LRU block cache size in MiB across all three databases (`--db-block-cache-mb`). When `null`, leaves electrs' default (24 MiB).";
    };

    dbWriteBufferSizeMb = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "RocksDB write buffer size in MiB per database (`--db-write-buffer-size-mb`; RAM usage scales with `size * 2 * 3`). When `null`, leaves electrs' default (256 MiB).";
    };

    dbParallelism = mkOption {
      # electrs converts db_parallelism to i32 with try_into().expect(...) (a5e1bd6 src/new_index/db.rs:111-114).
      type = types.nullOr (types.ints.between 1 2147483647);
      default = null;
      description = "RocksDB background thread and subcompaction count (`--db-parallelism`). When `null`, leaves electrs' default (2).";
    };

    cacheIndexFilterBlocks = mkOption {
      type = types.bool;
      default = false;
      description = "Pass `--cache-index-filter-blocks` so RocksDB stores SST index and filter blocks in the shared block cache (pinning L0) rather than unbounded on the heap.";
    };

    initialSyncBatchSize = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Blocks indexed per batch during initial sync (`--initial-sync-batch-size`). When `null`, leaves electrs' default (250).";
    };

    bitcoind.remote = remoteBitcoind.option {
      withUser = true;
      withPasswordFile = true;
      description = "Connect to a remote unpruned bitcoind over HTTP Basic Auth JSON-RPC instead of enabling local `services.tender-stack.bitcoind.${name}`.";
    };
  }) networks;

  config = {
    services.tender-stack.bitcoind = mapAttrs (_: _: { enable = true; }) localEnabled;

    systemd.services = mapAttrs' (
      name: network:
      let
        c = cfg.${name};
        isRemote = c.bitcoind.remote != null;
      in
      nameValuePair "esplora-${name}" {
        description = "Esplora (Blockstream electrs) over ${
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
            ExecStartPre = if isRemote then remoteCookie name network else cookieLink name network;
            ExecStart = "${c.package}/bin/electrs ${concatStringsSep " " (args name network)}";
            DynamicUser = true;
            SupplementaryGroups = optionals (!isRemote) [
              config.services.tender-stack.bitcoind.${name}.rpc.group
            ];
            RuntimeDirectory = stateDir name;
            RuntimeDirectoryMode = "0700";
            StateDirectory = stateDir name;
            StateDirectoryMode = "0700";
            # RocksDB keeps up to 100000 table files open (a5e1bd6 src/new_index/db.rs:102).
            LimitNOFILE = 131072;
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
      let
        mPort = cfg.${name}.monitoringPort;
        enabledNames = attrNames enabled;
        portColliders = filter (other: cfg.${other}.port == mPort) enabledNames;
        monColliders = filter (other: other > name && cfg.${other}.monitoringPort == mPort) enabledNames;
      in
      listener.assertions {
        cfg = cfg.${name};
        firewallEnabled = config.networking.firewall.enable;
        path = "services.tender-stack.esplora.${name}";
        server = "electrs";
      }
      ++ [
        {
          assertion =
            cfg.${name}.bitcoind.remote != null || config.services.tender-stack.bitcoind.${name}.prune == null;
          message = "services.tender-stack.esplora.${name} requires an unpruned bitcoind (electrs refuses pruned nodes): unset services.tender-stack.bitcoind.${name}.prune.";
        }
        {
          assertion = mPort == null || portColliders == [ ];
          message = "services.tender-stack.esplora.${name}.monitoringPort (${toString mPort}) collides with services.tender-stack.esplora.${head portColliders}.port (${toString mPort}): pick distinct ports.";
        }
        {
          assertion = mPort == null || monColliders == [ ];
          message = "services.tender-stack.esplora.${name}.monitoringPort (${toString mPort}) collides with services.tender-stack.esplora.${head monColliders}.monitoringPort: pick distinct ports.";
        }
        {
          # DynamicUser keeps the first a symlink; a mount below the second escapes RequiresMountsFor and, for a mode's directory, a mode switch.
          assertion =
            !(any (
              fs:
              let
                under = dir: fs.mountPoint == dir || hasPrefix "${dir}/" fs.mountPoint;
              in
              under "/var/lib/${stateDir name}" || hasPrefix "${privateDir name}/" fs.mountPoint
            ) (attrValues config.fileSystems));
          message = "services.tender-stack.esplora.${name}: fileSystems mounts /var/lib/${stateDir name}, ${privateDir name}'s contents, or a path below either: mount ${privateDir name} itself instead.";
        }
      ]
    ) (attrNames enabled);
  };
}
