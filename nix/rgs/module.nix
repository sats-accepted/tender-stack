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
      # 1ml.com's channel-count ranking and each node's announced socket, 2026-12-02 (spec 04).
      peers = [
        "02437c00ef5de2686a6bd60f8acb5c83d17010916010a15f479d5ef84c04f04485@67.208.234.136:9735"
        "027100442c3b79f606f80f322d98d499eefcb060599efc5d4ecb00209c2cb54190@3.230.33.224:9735"
        "034ea80f8b148c750463546bd999bf7321a0e6dfc60aaf84bd0400a2e8d376c0d5@213.174.156.79:9735"
        "0242a4ae0c5bef18048fbecf995094b74bfb0f7391418d71ed394784373f41e4f3@3.124.63.44:9735"
        "0294ac3e099def03c12a37e30fe5364b1223fd60069869142ef96580c8439c2e0a@47.242.126.50:26658"
        "02a98e8c590a1b5602049d6b21d8f4c8861970aa310762f42eae1b2be88372e924@44.249.221.198:10016"
        "03c8e5f583585cac1de2b7503a6ccd3c12ba477cfd139cd4905be504c2f48e86bd@34.73.189.183:9735"
      ];
    };

    # A custom signet: signet's genesis, so signet's chain hash.
    mutinynet = {
      rgsNetwork = "signet";
      httpPort = 38011;
      # mutinynet.com's connectivity ranking and each node's announced socket, 2026-12-02 (spec 04).
      peers = [
        "02465ed5be53d04fde66c9418ff14a5f2267723810176c9212b722e542dc1afb1b@45.79.52.207:9735"
        "035a4e767bb1be29ed20219b40f07d9be03656a5f83485821878963c05290a877c@54.158.203.78:9746"
        "037a909a67c064d23733935e6fe91bdb3e80f2813cd64e31110aca3b841f87c1d0@54.244.234.100:20706"
        "03fd9a377576df94cc7e458471c43c400630655083dee89df66c6ad38d1b7acffd@3.21.20.82:9735"
        "032f98a2d5596c6f7b9435009d421993b702f60c9344e416f8d9690c1b39396747@54.71.27.149:20460"
        "03e30fda71887a916ef5548a4d02b06fe04aaa1a8de9e24134ce7f139cf79d7579@64.23.192.68:9736"
        "026044f41646fa6830c2a5e13d12471be81dcc2f24f8cd0df19a29b3cc551ad467@46.224.104.12:39735"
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
