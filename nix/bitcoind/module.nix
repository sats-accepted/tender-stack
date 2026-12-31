# Spec: specs/architecture.md: bitcoind, one instance per network on nixpkgs' services.bitcoind.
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
    concatMap
    concatStringsSep
    escapeShellArg
    escapeShellArgs
    filter
    filterAttrs
    getExe
    getExe'
    literalMD
    mapAttrs
    mapAttrs'
    mapAttrsToList
    match
    mkEnableOption
    mkForce
    mkIf
    mkMerge
    mkOption
    nameValuePair
    optional
    optionalString
    optionals
    toIntBase10
    types
    unique
    ;

  cfg = config.services.tender-stack.bitcoind;
  hardening = import ../hardening.nix;
  address = import ../address.nix lib;
  listener = import ../listener.nix lib;
  notify = getExe' config.systemd.package "systemd-notify";

  # `chain`: the flag bitcoind and bitcoin-cli share.
  # `requires`: the capabilities a network's package must declare in passthru.tender-stack, and why.
  networks = {
    mainnet = {
      package = "bitcoind";
      carries = "stock Core built without its wallet";
      requires = { };
      rpcPort = 8332;
      p2pPort = 8333;
      chain = [ ];
      args = [ ];
    };

    # A private chain at height 0, which a client's own tests mine.
    regtest = {
      package = "bitcoind";
      carries = "stock Core built without its wallet";
      requires = { };
      rpcPort = 18443;
      p2pPort = 18444;
      chain = [ "-regtest" ];
      args = [ ];
    };

    mutinynet = {
      package = "bitcoind-mutinynet";
      carries = "Core built without its wallet, with -signetblocktime, which stock Core lacks";
      requires.signetBlockTime = "mutinynet's 30 s blocks need -signetblocktime";
      rpcPort = 38332;
      p2pPort = 38333;
      chain = [ "-signet" ];
      args = [
        "-signetchallenge=512102f7561d208dd9ae99bf497273e16f389bdbd6c4742ddb8e6b216e64fa2928ad8f51ae"
        "-signetblocktime=30"
        "-addnode=45.79.52.207:38333"
        "-dnsseed=0"
      ];
    };

    testnet4 = {
      package = "bitcoind";
      carries = "stock Core built without its wallet";
      requires = { };
      rpcPort = 48332;
      p2pPort = 48333;
      chain = [ "-testnet4" ];
      args = [ ];
    };

    signet = {
      package = "bitcoind";
      carries = "stock Core built without its wallet";
      requires = { };
      rpcPort = 58332;
      p2pPort = 58333;
      chain = [ "-signet" ];
      args = [ ];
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

  hmacUsers = users: filterAttrs (_: u: u.passwordHMAC != null) users;
  fileUsers = users: filterAttrs (_: u: u.passwordFile != null) users;
  authFile = name: "${dirOf cfg.${name}.rpc.cookieFile}/rpcauth.conf";

  # Core's rpcauth: HMAC-SHA256 keyed by the salt's hex text, over the password (share/rpcauth/rpcauth.py).
  writeAuth =
    name:
    let
      inherit (config.services.bitcoind.${name}) user;
    in
    pkgs.writeShellScript "bitcoind-${name}-rpcauth" ''
      set -euo pipefail
      export HOME=/var/empty
      umask 077
      tmp=${escapeShellArg "${authFile name}.new"}
      : >"$tmp"
      ${concatStringsSep "\n" (
        mapAttrsToList (rpcUser: u: ''
          if ! password=$(cat -- ${escapeShellArg u.passwordFile}); then
            echo ${escapeShellArg "skipping RPC user ${rpcUser}: cannot read ${u.passwordFile}"} >&2
          elif [ -z "$password" ]; then
            echo ${escapeShellArg "skipping RPC user ${rpcUser}: ${u.passwordFile} is empty"} >&2
          else
            salt=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
            hmac=$(printf %s "$password" | ${getExe pkgs.openssl} dgst -sha256 -hmac "$salt" -r | cut -d' ' -f1)
            echo "rpcauth=${rpcUser}:$salt\$$hmac" >>"$tmp"
          fi
        '') (fileUsers cfg.${name}.rpc.users)
      )}
      chown ${escapeShellArg "${user}:"} "$tmp"
      mv "$tmp" ${escapeShellArg (authFile name)}
    '';

  # Core sets IPV6_V6ONLY (v32.1 src/httpserver.cpp:750) and fails a wildcard beside a bound address (:771-776).
  v4Binds =
    rpc:
    let
      v4 = filter address.isIPv4 rpc.bind;
    in
    if any address.isWildcard v4 then
      [ "0.0.0.0" ]
    else
      [ "127.0.0.1" ] ++ unique (filter (a: a != "127.0.0.1") v4);

  v6Binds =
    rpc:
    let
      v6 = filter address.isIPv6 rpc.bind;
    in
    if any address.isWildcard v6 then
      [ "[::]" ]
    else
      [ "[::1]" ]
      ++ map (a: "[${a}]") (unique (map address.normalizeIPv6 (filter (a: !address.isLoopback a) v6)));

  # Wildcards are never assigned to an interface, so wait only for explicit non-loopback addresses per family.
  awaited =
    rpc:
    let
      v4 = filter address.isIPv4 rpc.bind;
      v6 = filter address.isIPv6 rpc.bind;
      waitV4 = if any address.isWildcard v4 then [ ] else unique (filter (a: !address.isLoopback a) v4);
      waitV6 =
        if any address.isWildcard v6 then
          [ ]
        else
          unique (map address.normalizeIPv6 (filter (a: !address.isLoopback a) v6));
    in
    waitV4 ++ waitV6;

  isPortNumber =
    portStr:
    let
      p = toIntBase10 portStr;
    in
    p >= 1 && p <= 65535;
  isIpHostPort =
    s:
    let
      v6 = match "^\\[([0-9a-fA-F:]+)]:([1-9][0-9]{0,4})$" s;
      v4 = match "^([^:]+):([1-9][0-9]{0,4})$" s;
    in
    if v6 != null then
      let
        host = builtins.elemAt v6 0;
        port = builtins.elemAt v6 1;
      in
      address.isIPv6 host && address.ipType.check host && isPortNumber port
    else if v4 != null then
      address.isIPv4 (builtins.elemAt v4 0) && isPortNumber (builtins.elemAt v4 1)
    else
      false;
  proxyType = types.addCheck types.str isIpHostPort // {
    description = "IPv4 or non-link-local IPv6 SOCKS5 proxy address (ipv4:port or [ipv6]:port)";
  };

  p2pV4Binds =
    p2p:
    let
      v4 = filter address.isIPv4 p2p.bind;
    in
    if any address.isWildcard v4 then [ "0.0.0.0" ] else unique v4;

  p2pV6Binds =
    p2p:
    let
      v6 = filter address.isIPv6 p2p.bind;
    in
    if any address.isWildcard v6 then
      [ "[::]" ]
    else
      map (a: "[${a}]") (unique (map address.normalizeIPv6 v6));

  p2pBinds =
    p2p: optionals p2p.listen (map (addr: "-bind=${addr}") (p2pV4Binds p2p ++ p2pV6Binds p2p));

  allAwaited = c: unique (awaited c.rpc ++ optionals c.p2p.listen (awaited c.p2p));

  # Core binds what -rpcbind lists, loopback only if listed, and starts if any bind succeeds.
  binds =
    rpc:
    optionals (rpc.bind != [ ]) (
      map (addr: "-rpcbind=${addr}") (v4Binds rpc ++ v6Binds rpc)
      ++ map (source: "-rpcallowip=${source}") rpc.allowFrom
    );

  # -noconf: a caller's bitcoin.conf could set rpcpassword, which replaces the cookie.
  cli =
    name: network:
    let
      inherit (cfg.${name}) rpc;
      command = escapeShellArgs (
        [
          (getExe' cfg.${name}.package "bitcoin-cli")
          "-noconf"
          "-rpcconnect=127.0.0.1"
          "-rpcport=${toString rpc.port}"
          "-rpccookiefile=${rpc.cookieFile}"
        ]
        ++ network.chain
      );
    in
    pkgs.writeShellScriptBin "bitcoin-cli-${name}" ''
      set -euo pipefail
      uid=$(${getExe' pkgs.coreutils "id"} -u)
      if [ "$uid" -eq 0 ]; then
        exec ${getExe' pkgs.coreutils "env"} -i HOME=/var/empty \
          ${getExe' pkgs.util-linux "runuser"} -u ${
            escapeShellArg config.services.bitcoind.${name}.user
          } -- ${command} "$@"
      fi
      exec ${command} "$@"
    '';

  awaitBinds =
    name: addresses:
    pkgs.writeShellScript "bitcoind-${name}-await-binds" ''
      export HOME=/var/empty
      deadline=$((SECONDS + 60))
      addresses=(${escapeShellArgs addresses})
      for address in "''${addresses[@]}"; do
        # Skip tentative and dadfailed IPv6 addresses so Core does not race DAD with EADDRNOTAVAIL.
        until [ -n "$(${getExe' pkgs.iproute2 "ip"} -o addr show to "$address" -tentative -dadfailed)" ]; do
          if ((SECONDS >= deadline)); then
            if [ -n "$(${getExe' pkgs.iproute2 "ip"} -o addr show to "$address")" ]; then
              echo "$address is still tentative or dadfailed after 60 s; not starting without it" >&2
            else
              echo "no interface has $address after 60 s; not starting without it" >&2
            fi
            exit 1
          fi
          sleep 1
        done
      done
    '';
in
{
  imports = [ ../backups.nix ];

  options.services.tender-stack.bitcoind = mapAttrs (name: network: {
    enable = mkEnableOption "bitcoind following ${name}, outbound peers only by default (opt-in inbound P2P via `p2p.listen`), RPC on loopback (Core's default)";

    package = mkOption {
      type = types.package;
      default = config.services.tender-stack.internal.packages.${network.package};
      defaultText = literalMD "this flake's `packages.${network.package}`, or built from `pkgs` when `services.tender-stack.useVersionLockedPkgs` is false";
      description = concatStringsSep " " (
        [
          "Bitcoin Core for ${name}. The default is ${network.carries}. Unless a package declares `passthru.tender-stack.noWallet` or `wallet` is on, the unit passes `-disablewallet`, so Core loads no wallet and serves no wallet RPC."
        ]
        ++ mapAttrsToList (
          capability: why:
          "While ${name} is enabled, evaluation fails for a package that does not declare `passthru.tender-stack.${capability}`: ${why}."
        ) network.requires
      );
    };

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

    wallet = mkOption {
      type = types.bool;
      default = false;
      description = "Serve Core's wallet RPC: the unit leaves out `-disablewallet`. The package must be built with the wallet, which the defaults are not. Every client of the cookie then reaches the wallet's calls, and the data directory holds the wallets' keys, which exist nowhere else.";
    };

    rest.enable = mkEnableOption "Core's REST interface on the RPC port; it takes no credentials, so whoever reaches the port reads it";

    p2p = {
      listen = mkOption {
        type = types.bool;
        default = false;
        description = "Accept inbound P2P connections (`-listen=1 -listenonion=0 -natpmp=0`); off by default (`-listen=0`).";
      };

      port = mkOption {
        type = types.port;
        default = network.p2pPort;
        description = "P2P listen port passed as `-port` when `p2p.listen` is on.";
      };

      bind = mkOption {
        type = types.listOf address.ipType;
        default = [ ];
        example = [ "192.0.2.1" ];
        description = "IPv4 or non-link-local IPv6 addresses P2P listens on (`-bind`) when `p2p.listen` is on. Empty lets Core bind every interface. Explicit non-loopback non-wildcard addresses are awaited up to 60 s (clearing IPv6 DAD) before starting.";
      };

      firewall = {
        managed = mkOption {
          type = types.bool;
          default = true;
          description = "Require `networking.firewall.enable` when `p2p.listen` binds beyond loopback, and manage rules for `p2p.firewall.interfaces`. Set false to opt out for external firewalls.";
        };

        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "eth0" ];
          description = "Interfaces whose firewall admits `p2p.port` when `p2p.listen` is on.";
        };
      };
    };

    dbCache = mkOption {
      type = types.nullOr (types.ints.between 4 16384);
      default = null;
      example = 4096;
      description = "Maximum database cache size in MiB (`-dbcache`). Null leaves Core's default.";
    };

    prune = mkOption {
      type = types.nullOr (
        types.addCheck types.int (n: n >= 550) // { description = "integer of at least 550"; }
      );
      default = null;
      example = 10000;
      description = "Automatic block-pruning target in MiB (`-prune`), at least 550. Incompatible with `txindex`, `esplora`, `rgs`, and `ldk-server` without `rgsServerUrl`.";
    };

    proxy = mkOption {
      type = types.nullOr proxyType;
      default = null;
      example = "127.0.0.1:9050";
      description = "SOCKS5 proxy (`-proxy`, `ipv4:port` or `[ipv6]:port`) for outbound connections, also setting `-listenonion=0`.";
    };

    rpc = {
      port = mkOption {
        type = types.port;
        default = network.rpcPort;
        readOnly = true;
        description = "Port bitcoind's RPC listens on, on 127.0.0.1, ::1 and `rpc.bind`.";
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
                type = types.nullOr (types.strMatching "[0-9a-f]+\\$[0-9a-f]{64}");
                default = null;
                description = "`<salt>$<hmac>`, as Core's share/rpcauth/rpcauth.py prints it. It lands in the Nix store, so the password behind it must be long and random. Set this or `passwordFile`.";
              };
              passwordFile = mkOption {
                type = types.nullOr (
                  types.pathWith {
                    inStore = false;
                    absolute = true;
                  }
                );
                default = null;
                example = "/run/secrets/bitcoind-rpc-password";
                description = "File holding the password, readable by root, trailing newlines ignored. Each start derives a freshly salted HMAC from it into `rpcauth.conf` beside the cookie. A start that finds it missing, unreadable or empty leaves the user out until bitcoind next starts, so create it before bitcoind starts. Set this or `passwordHMAC`.";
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

      bind = mkOption {
        type = types.listOf address.ipType;
        default = [ ];
        example = [ "10.0.0.1" ];
        description = "IPv4 or non-link-local IPv6 addresses (excluding ::ffff:0:0/96 and fe80::/10) RPC and REST listen on besides loopback. The start waits up to 60 s for each explicit non-loopback address to be assigned and, for IPv6, to pass DAD, then fails and is retried. `0.0.0.0` or `::` covers its own address family (including that family's loopback) without waiting, while leaving explicit addresses in the other family awaited.";
      };

      allowFrom = mkOption {
        type = types.listOf address.cidrType;
        default = [ ];
        example = [ "10.0.0.2" ];
        description = "IPv4 or IPv6 addresses or CIDR subnets (excluding IPv4-mapped IPv6) RPC and REST accept connections from besides loopback. Set with `rpc.bind`.";
      };
    };
  }) networks;

  config = {
    services.tender-stack.internal.stateDirectories = concatMap (
      name: [ config.services.bitcoind.${name}.dataDir ] ++ blocksDirs name
    ) (attrNames enabled);

    services.bitcoind = mapAttrs (name: network: {
      enable = true;
      inherit (cfg.${name}) package dbCache prune;
      port = if cfg.${name}.p2p.listen then cfg.${name}.p2p.port else null;
      rpc = {
        port = network.rpcPort;
        users = mapAttrs (_: u: { inherit (u) passwordHMAC; }) (hmacUsers cfg.${name}.rpc.users);
      };
      # Core takes includeconf only from a conf file, never the command line.
      extraConfig = optionalString (
        fileUsers cfg.${name}.rpc.users != { }
      ) "includeconf=${authFile name}";
      extraCmdlineOptions =
        network.chain
        ++ network.args
        ++ [
          (if cfg.${name}.p2p.listen then "-listen=1" else "-listen=0")
          "-txindex=${if cfg.${name}.txindex then "1" else "0"}"
          "-rpccookiefile=${cfg.${name}.rpc.cookieFile}"
          # The directory gates the cookie: only rpc.group can enter it.
          "-rpccookieperms=all"
          "-startupnotify='${notify} --ready'"
          "-shutdownnotify='${notify} --stopping'"
        ]
        ++ optional (cfg.${name}.p2p.listen || cfg.${name}.proxy != null) "-listenonion=0"
        ++ optional cfg.${name}.p2p.listen "-natpmp=0"
        ++ p2pBinds cfg.${name}.p2p
        ++ optional (cfg.${name}.proxy != null) "-proxy=${cfg.${name}.proxy}"
        ++ map (dir: "-blocksdir=${dir}") (blocksDirs name)
        ++ optional cfg.${name}.rest.enable "-rest"
        ++ whitelists cfg.${name}.rpc.users
        ++ binds cfg.${name}.rpc
        ++ optional (
          !cfg.${name}.wallet && cfg.${name}.package.tender-stack.noWallet or false != true
        ) "-disablewallet";
    }) enabled;

    environment.systemPackages = mapAttrsToList cli enabled;

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (
        name: _:
        let
          inherit (cfg.${name}) p2p;
        in
        mkIf p2p.listen (listener.rules p2p)
      ) enabled
    );

    assertions = concatMap (
      name:
      let
        c = cfg.${name};
        inherit (c) rpc package p2p;
        bindsBeyondLoopback = p2p.bind == [ ] || any (a: !address.isLoopback a) p2p.bind;
      in
      mapAttrsToList (capability: why: {
        assertion = package.tender-stack.${capability} or false == true;
        message = "services.tender-stack.bitcoind.${name}.package does not declare passthru.tender-stack.${capability}, and ${why}: use packages.${networks.${name}.package}, or a build that has it and declares it.";
      }) networks.${name}.requires
      ++ concatMap (user: [
        {
          assertion = builtins.match "[A-Za-z0-9_-]+" user != null && user != "__cookie__";
          message = "services.tender-stack.bitcoind.${name}.rpc.users names ${user}: a name takes letters, digits, _ and - alone, and __cookie__ is the cookie's.";
        }
        {
          assertion = (rpc.users.${user}.passwordHMAC == null) != (rpc.users.${user}.passwordFile == null);
          message = "services.tender-stack.bitcoind.${name}.rpc.users.${user} takes passwordHMAC or passwordFile: set exactly one.";
        }
      ]) (attrNames rpc.users)
      ++ [
        {
          assertion = !(c.wallet && package.tender-stack.noWallet or false == true);
          message = "services.tender-stack.bitcoind.${name}.wallet is on, but package declares passthru.tender-stack.noWallet, a build without the wallet: set package to a build with it that ${name} accepts, such as packages.${networks.${name}.package} rebuilt with the wallet, or turn wallet off.";
        }
        {
          # Core ignores -rpcbind without -rpcallowip, and admits sources it cannot be reached from otherwise.
          assertion = (rpc.bind == [ ]) == (rpc.allowFrom == [ ]);
          message = "services.tender-stack.bitcoind.${name}.rpc.bind and services.tender-stack.bitcoind.${name}.rpc.allowFrom go together: set both, or neither.";
        }
        {
          assertion = p2p.listen || p2p.firewall.interfaces == [ ];
          message = "services.tender-stack.bitcoind.${name}.p2p.firewall.interfaces names interfaces, but p2p.listen is off: enable p2p.listen or clear p2p.firewall.interfaces.";
        }
        {
          assertion = p2p.listen || p2p.bind == [ ];
          message = "services.tender-stack.bitcoind.${name}.p2p.bind sets addresses, but p2p.listen is off (Core refuses -bind with -listen=0): enable p2p.listen or clear p2p.bind.";
        }
        {
          assertion =
            !p2p.listen || !p2p.firewall.managed || !bindsBeyondLoopback || config.networking.firewall.enable;
          message = "services.tender-stack.bitcoind.${name}.p2p.listen binds beyond loopback while networking.firewall.enable is off: enable the NixOS firewall, bind loopback only, or set p2p.firewall.managed = false.";
        }
        {
          assertion = p2p.firewall.managed || p2p.firewall.interfaces == [ ];
          message = "services.tender-stack.bitcoind.${name}.p2p.firewall.interfaces cannot be set while p2p.firewall.managed is false: clear p2p.firewall.interfaces or set p2p.firewall.managed = true.";
        }
        {
          assertion = p2p.firewall.interfaces == [ ] || bindsBeyondLoopback;
          message = "services.tender-stack.bitcoind.${name}.p2p.firewall.interfaces names interfaces, but p2p.bind is loopback only: bind a non-loopback address (or leave p2p.bind empty) or clear p2p.firewall.interfaces.";
        }
        {
          assertion = !(c.prune != null && c.txindex);
          message = "services.tender-stack.bitcoind.${name}.prune cannot be enabled with txindex (Bitcoin Core rejects -prune with -txindex): unset prune, or disable txindex (and services.tender-stack.fulcrum.${name}, which enables txindex).";
        }
      ]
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
            # Outside the sandbox: ip needs netlink, which RestrictAddressFamilies denies.
            ExecStartPre =
              optional (allAwaited cfg.${name} != [ ]) "+${awaitBinds name (allAwaited cfg.${name})}"
              ++ optional (fileUsers cfg.${name}.rpc.users != { }) "+${writeAuth name}";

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
