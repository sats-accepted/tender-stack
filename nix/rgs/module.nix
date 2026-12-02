# Spec 04: RGS, one rapid gossip sync server per network over services.lsp.bitcoind's REST, its v2 snapshots served by nginx.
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
    genAttrs
    getExe
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkMerge
    mkOption
    nameValuePair
    optionalAttrs
    types
    ;

  cfg = config.services.lsp.rgs;
  hardening = import ../hardening.nix;
  package = packages.${pkgs.stdenv.hostPlatform.system}.rapid-gossip-sync-server;
  restartSec = 30;

  networks = {
    mainnet = {
      rgsNetwork = "bitcoin";
      # RGS README's demo port.
      httpPort = 8011;
      # mempool.space's connectivity ranking and each node's announced socket, 2026-11-29 (spec 04).
      peers = [
        "0242a4ae0c5bef18048fbecf995094b74bfb0f7391418d71ed394784373f41e4f3@3.124.63.44:9735"
        "03ccc570ec6aaff08d5435b3413f4b4af8175728a1ed244e4710121c8f5af6ea07@43.173.253.2:9735"
        "027100442c3b79f606f80f322d98d499eefcb060599efc5d4ecb00209c2cb54190@3.230.33.224:9735"
        "0324ba2392e25bff76abd0b1f7e4b53b5f82aa53fddc3419b051b6c801db9e2247@54.244.234.100:20465"
        "03423790614f023e3c0cdaa654a3578e919947e4c3a14bf5044e7c787ebd11af1a@5.187.6.197:9735"
      ];
    };

    # A custom signet: signet's genesis, so signet's chain hash.
    mutinynet = {
      rgsNetwork = "signet";
      httpPort = 38011;
      # mutinynet.com's connectivity ranking and each node's announced socket, 2026-11-29 (spec 04).
      peers = [
        "02465ed5be53d04fde66c9418ff14a5f2267723810176c9212b722e542dc1afb1b@45.79.52.207:9735"
        "032ae843e4d7d177f151d021ac8044b0636ec72b1ce3ffcde5c04748db2517ab03@45.79.201.241:9735"
        "03cee927407b7bb8bc3351f7b755c24c7d9b7969d5bef7c0757c7185b225e4d7cc@54.244.234.100:20568"
        "036c9802e6b733ed12b79b589f74938602606088a3d130e5a7fc1a930574dcf68d@54.244.234.100:20530"
      ];
    };

    # No public peers: the host names its own.
    regtest = {
      rgsNetwork = "regtest";
      httpPort = 18011;
    };
  };

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;

  postgres = mapAttrs (
    name: _:
    import ../postgresql.nix { inherit pkgs hardening; } {
      name = "rgs-${name}-postgresql";
      description = "PostgreSQL for rgs-${name}";
      role = "rgs-${name}";
      inherit restartSec;
    }
  ) enabled;

  # Static files need none of nixpkgs' third-party modules.
  nginx = pkgs.nginx.override { modules = [ ]; };

  onLoopback = name: lib.hasPrefix "127." cfg.${name}.bindAddress;

  # ldk-node asks for `<server url>/<timestamp>`; RGS writes `<timestamp>.bin`.
  nginxConfig =
    name:
    pkgs.writeText "rgs-${name}-http.conf" ''
      daemon off;
      pid /run/rgs-${name}-http/nginx.pid;
      events {}
      http {
        access_log syslog:server=unix:/dev/log,nohostname;
        server_tokens off;
        types {}
        default_type application/octet-stream;
        server {
          listen ${cfg.${name}.bindAddress}:${toString cfg.${name}.port};
          location ~ ^/snapshot/v2/([0-9]+)$ {
            root /var/lib/rgs-${name}/symlinks;
            try_files /v2/$1.bin =404;
          }
          location / {
            return 404;
          }
        }
      }
    '';

  users = concatMap (name: [
    "rgs-${name}"
    "rgs-${name}-postgresql"
  ]) (attrNames enabled);
in
{
  options.services.lsp.rgs = mapAttrs (name: network: {
    enable = mkEnableOption "a rapid gossip sync server for ${name}, over services.lsp.bitcoind.${name}'s REST, which it enables, with its own PostgreSQL";

    peers =
      mkOption {
        type = types.nonEmptyListOf (types.strMatching "0[23][0-9a-f]{64}@[^,[:space:]]+:[0-9]+");
        example = [ "<node id>@<host>:9735" ];
        description = "Lightning nodes RGS takes gossip from, as `<node id>@<host>:<port>`. It asks the two-week backlog of the first five that connect, so name nodes that answer it.";
      }
      // optionalAttrs (network ? peers) { default = network.peers; };

    bindAddress = mkOption {
      type = types.strMatching "((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])";
      default = "127.0.0.1";
      example = "0.0.0.0";
      description = "IPv4 address the snapshots are served on.";
    };

    port = mkOption {
      # nginx runs unprivileged, so it cannot bind below 1024.
      type = types.ints.between 1024 65535;
      default = network.httpPort;
      description = "Port the snapshots are served on, over plain HTTP at `/snapshot/v2/<timestamp>`.";
    };

    firewall.interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      description = "Interfaces whose firewall admits `port`. Plain HTTP carries the graph unsigned, so name links whose path is trusted.";
    };
  }) networks;

  config = {
    services.lsp.bitcoind = mapAttrs (_: _: {
      enable = true;
      rest.enable = true;
    }) enabled;

    systemd.services = mkMerge [
      (mapAttrs' (name: _: nameValuePair "rgs-${name}-postgresql" postgres.${name}.service) enabled)

      (mapAttrs' (
        name: network:
        let
          user = "rgs-${name}";
          inherit (config.services.lsp.bitcoind.${name}) rpc;
        in
        nameValuePair user {
          description = "Rapid gossip sync server for ${name}";
          wantedBy = [ "multi-user.target" ];
          wants = [
            "${user}-postgresql.service"
            "bitcoind-${name}.service"
          ];
          after = [
            "${user}-postgresql.service"
            "bitcoind-${name}.service"
          ];
          environment = {
            RAPID_GOSSIP_SYNC_SERVER_NETWORK = network.rgsNetwork;
            RAPID_GOSSIP_SYNC_SERVER_DB_HOST = postgres.${name}.socketDir;
            RAPID_GOSSIP_SYNC_SERVER_DB_USER = user;
            RAPID_GOSSIP_SYNC_SERVER_DB_NAME = user;
            # RGS lowercases it, so it must be lowercase already.
            RAPID_GOSSIP_SYNC_SERVER_CACHES_PATH = "/var/lib/${user}";
            BITCOIN_REST_DOMAIN = "127.0.0.1";
            BITCOIN_REST_PORT = toString rpc.port;
            LN_PEERS = concatStringsSep "," cfg.${name}.peers;
          };
          serviceConfig = hardening // {
            ExecStart = getExe package;
            User = user;
            StateDirectory = user;
            StateDirectoryMode = "0750";
            # Snapshots are readable by the group, for whatever serves them.
            UMask = "0027";
            Restart = "always";
            RestartSec = restartSec;
            # A line per 3-hour step since 2022 and per link, each generation: past journald's rate limit.
            LogFilterPatterns = "~] (i: [0-9]+, referenced scope|Symlinking):";
            # Not for PostgreSQL: its peer auth would see this uid as nobody.
            PrivateUsers = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        }
      ) enabled)

      (mapAttrs' (
        name: _:
        nameValuePair "rgs-${name}-http" {
          description = "HTTP server for rgs-${name}'s snapshots";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = hardening // {
            # -e: before reading the config, nginx opens its compiled-in log path.
            ExecStart = "${getExe nginx} -e stderr -c ${nginxConfig name}";
            DynamicUser = true;
            SupplementaryGroups = [ "rgs-${name}" ];
            RuntimeDirectory = "rgs-${name}-http";
            Restart = "always";
            RestartSec = restartSec;
            PrivateUsers = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        }
      ) enabled)
    ];

    assertions = concatMap (name: [
      {
        assertion = cfg.${name}.firewall.interfaces == [ ] || !onLoopback name;
        message = "services.lsp.rgs.${name}.firewall.interfaces opens a port rgs-${name}-http does not listen on: set services.lsp.rgs.${name}.bindAddress to an address those interfaces reach, such as 0.0.0.0.";
      }
      {
        assertion = onLoopback name || config.networking.firewall.enable;
        message = "services.lsp.rgs.${name}.bindAddress is beyond loopback while networking.firewall.enable is off, so nothing the module can see filters rgs-${name}-http's port: enable the firewall or bind to 127.0.0.1.";
      }
    ]) (attrNames enabled);

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (
        name: _:
        genAttrs cfg.${name}.firewall.interfaces (_: {
          allowedTCPPorts = [ cfg.${name}.port ];
        })
      ) enabled
    );

    users = {
      users = genAttrs users (name: {
        isSystemUser = true;
        group = name;
      });
      groups = genAttrs users (_: { });
    };
  };
}
