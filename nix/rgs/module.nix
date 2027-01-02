# Spec: specs/architecture.md: RGS, one rapid gossip sync server per network over services.tender-stack.bitcoind's REST, its v2 snapshots optionally served by nginx.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    attrNames
    attrValues
    concatMap
    concatStringsSep
    filterAttrs
    genAttrs
    getExe
    literalExpression
    literalMD
    mapAttrs
    mapAttrs'
    mapAttrsToList
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    mod
    nameValuePair
    optionalAttrs
    optionalString
    optionals
    types
    unique
    ;

  cfg = config.services.tender-stack.rgs;
  hardening = import ../hardening.nix;
  restartSec = 30;

  # testnet4 is omitted: pinned rgs (9fbacc1 src/config.rs:44-54) panics on "testnet4".
  networks = {
    mainnet = {
      rgsNetwork = "bitcoin";
      # RGS README's demo port.
      httpPort = 8011;
      # 1ml.com's channel-count ranking and each node's announced socket, 2026-12-02 (specs/upstream-evidence.md).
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
      # mutinynet.com's connectivity ranking and each node's announced socket, 2026-12-02 (specs/upstream-evidence.md).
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

    signet = {
      rgsNetwork = "signet";
      httpPort = 58011;
    };
  };

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  localEnabled = filterAttrs (name: _: cfg.${name}.bitcoind.remote == null) enabled;
  httpEnabled = filterAttrs (name: _: cfg.${name}.http.enable) enabled;
  supportsConfigurableInterval =
    name: (cfg.${name}.package.tender-stack.configurableInterval or false) == true;
  address = import ../address.nix lib;
  remoteBitcoind = import ../remote-bitcoind.nix lib;

  postgresql = import ../postgresql.nix {
    inherit lib pkgs hardening;
    inaccessiblePaths = config.services.tender-stack.internal.localResolverPaths;
  };

  postgres = mapAttrs (
    name: _:
    postgresql.cluster {
      name = "rgs-${name}-postgresql";
      description = "PostgreSQL for rgs-${name}";
      role = "rgs-${name}";
      cliName = "psql-rgs-${name}";
      inherit restartSec;
      inherit (cfg.${name}) backup;
      backupOption = "services.tender-stack.rgs.${name}.backup";
    }
  ) enabled;

  # Static files need none of nixpkgs' third-party modules.
  nginx = pkgs.nginx.override { modules = [ ]; };

  listener = import ../listener.nix lib;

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
          listen ${listener.hostPort cfg.${name}};
          location ~ "^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$" {
            root /var/lib/rgs-${name}/symlinks;
            try_files /v2/$variant$ts.bin /v2/''${variant}0.bin =404;
          }
          location / {
            return 404;
          }
        }
      }
    '';

  freshnessCheck =
    name:
    let
      user = "rgs-${name}";
      maxAge = toString cfg.${name}.freshnessCheck.maxAge;
      pruningEnabled = cfg.${name}.pruning.enable;
    in
    pkgs.writeShellScript "${user}-freshness-check" ''
      set -euo pipefail
      v2_full="/var/lib/${user}/symlinks/v2/0.bin"
      ${optionalString pruningEnabled ''
        v2_pruned_full="/var/lib/${user}/symlinks/v2/pruned/0.bin"
        stats_file="/var/lib/${user}/symlinks/snapshot_stats.json"
      ''}
      update_time="/var/lib/${user}/symlinks/update_time.txt"
      runtime_dir="/run/${user}"
      max_age=${maxAge}
      initial_sync_grace=$(( max_age > 14400 ? max_age : 14400 ))

      ts=""
      # RGS moves snapshots/ and symlinks/ aside before renaming pending dirs into place (src/snapshot.rs:1221-1288).
      for attempt in 1 2 3 4 5; do
        if [ -s "$v2_full" ] ${optionalString pruningEnabled ''&& [ -s "$v2_pruned_full" ] ''}&& raw=$(cat "$update_time" 2>/dev/null) && [ -n "$raw" ]; then
          ts=$raw
          break
        fi
        if [ "$attempt" -lt 5 ]; then
          sleep 3
        fi
      done

      now=$(date +%s)

      if [ -z "$ts" ]; then
        if [ ! -e "$update_time" ] && [ -d "$runtime_dir" ]; then
          started=$(stat -c %Y "$runtime_dir")
          uptime=$((now - started))
          if [ "$uptime" -le "$initial_sync_grace" ]; then
            echo "${user}: no snapshot yet; within initial-sync grace (''${uptime}s <= ''${initial_sync_grace}s)"
            exit 0
          fi
          echo "${user}: no snapshot after ''${uptime}s (grace ''${initial_sync_grace}s): $update_time missing" >&2
          exit 1
        fi
        ${optionalString pruningEnabled ''
          if [ -s "$v2_full" ] && [ ! -e "$v2_pruned_full" ] && [ ! -L "$v2_pruned_full" ] \
            && raw=$(cat "$update_time" 2>/dev/null) && [[ $raw =~ ^[0-9]+$ ]]; then
            age=$((now - 10#$raw))
            if [ -d "$runtime_dir" ] \
              && ! grep -Eq '"dual_endpoints"[[:space:]]*:[[:space:]]*true' "$stats_file" 2>/dev/null; then
              if [ "$age" -gt "$initial_sync_grace" ]; then
                echo "${user}: snapshot stale (update_time=$raw, age=''${age}s > grace=''${initial_sync_grace}s) and $v2_pruned_full missing; inspect journalctl -u ${user}.service" >&2
                exit 1
              fi
              started=$(stat -c %Y "$runtime_dir")
              uptime=$((now - started))
              if [ "$uptime" -le "$initial_sync_grace" ]; then
                echo "${user}: no pruned snapshot yet; within dual-endpoint initial-sync grace (''${uptime}s <= ''${initial_sync_grace}s)"
                exit 0
              fi
              echo "${user}: no pruned snapshot after ''${uptime}s (grace ''${initial_sync_grace}s): $v2_pruned_full missing; inspect journalctl -u ${user}.service" >&2
              exit 1
            fi
            if [ "$age" -gt "$max_age" ]; then
              echo "${user}: snapshot stale (update_time=$raw, age=''${age}s > maxAge=''${max_age}s) and $v2_pruned_full missing; inspect journalctl -u ${user}.service" >&2
              exit 1
            fi
          fi
          missing=""
          [ -s "$v2_full" ] || missing="$v2_full"
          [ -s "$v2_pruned_full" ] || missing="''${missing:+$missing, }$v2_pruned_full"
          { [ -r "$update_time" ] && [ -s "$update_time" ]; } || missing="''${missing:+$missing, }$update_time"
          echo "${user}: snapshot missing or unreadable (''${missing:-$v2_full, $v2_pruned_full, $update_time}); inspect journalctl -u ${user}.service" >&2
        ''}${
          optionalString (!pruningEnabled) ''
            missing=""
            [ -s "$v2_full" ] || missing="$v2_full"
            { [ -r "$update_time" ] && [ -s "$update_time" ]; } || missing="''${missing:+$missing, }$update_time"
            echo "${user}: snapshot missing or unreadable (''${missing:-$v2_full, $update_time}); inspect journalctl -u ${user}.service" >&2
          ''
        }
        exit 1
      fi

      if [[ ! $ts =~ ^[0-9]+$ ]]; then
        echo "${user}: malformed timestamp in $update_time: $ts" >&2
        exit 1
      fi

      age=$((now - 10#$ts))
      if [ "$age" -gt "$max_age" ]; then
        echo "${user}: snapshot stale (update_time=$ts, age=''${age}s > maxAge=''${max_age}s)" >&2
        exit 1
      fi
    '';

  users = concatMap (name: [
    "rgs-${name}"
    "rgs-${name}-postgresql"
  ]) (attrNames enabled);
in
{
  imports = [
    ../backups.nix
    ../resolver-mask.nix
    {
      options.services.tender-stack.rgs = mapAttrs (
        _: network:
        listener.options {
          bindAddress = "IPv4 or IPv6 address the snapshots are served on.";
          port = {
            # nginx runs unprivileged, so it cannot bind below 1024.
            type = types.ints.between 1024 65535;
            default = network.httpPort;
            description = "Port the snapshots are served on, over plain HTTP at `/snapshot/v2/<timestamp>` (unpruned) and, when `pruning.enable` is true, `/snapshot/v2/pruned/<timestamp>` (bounded).";
          };
          interfaces = "Interfaces whose firewall admits `port`. Plain HTTP carries the graph unsigned, so name links whose path is trusted.";
        }
      ) networks;
    }
  ];

  options.services.tender-stack.rgs = mapAttrs (
    name: network:
    let
      prunedByDefault = name == "mainnet" || name == "mutinynet";
    in
    {
      enable = mkEnableOption "a rapid gossip sync server for ${name}, over services.tender-stack.bitcoind.${name}'s REST (enabled automatically when `bitcoind.remote` is unset), with its own PostgreSQL";

      package = mkOption {
        type = types.package;
        default = config.services.tender-stack.internal.packages.rapid-gossip-sync-server;
        defaultText = literalMD "this flake's `packages.rapid-gossip-sync-server`, or built from `pkgs` when `services.tender-stack.useVersionLockedPkgs` is false";
        description = "RGS for ${name}, run as its `bin/rapid-gossip-sync-server`. The default carries upstream PR #109 (5e9bf58), the cached-graph restart catch-up fix (7958856), stable-criteria snapshot pruning (f9fa15d), dual unpruned/pruned v2 endpoints with rename-aside swap recovery (997269e), configurable interval/granularity, optional v1 suppression, bounded symlinks, and a 3-hour day-5k reminder window (e0152f7), and optional `/rest/getutxos/` spentness checking for pruned snapshots (9fbacc1).";
      };

      peers =
        mkOption {
          type = types.nonEmptyListOf (types.strMatching "0[23][0-9a-f]{64}@[^,[:space:]]+:[0-9]+");
          example = [ "<node id>@<host>:9735" ];
          description = "Lightning nodes RGS takes gossip from, as `<node id>@<host>:<port>`. It asks the two-week backlog of the first five that connect, so name nodes that answer it.";
        }
        // optionalAttrs (network ? peers) { default = network.peers; };

      pruning = {
        enable = mkOption {
          type = types.bool;
          default = prunedByDefault;
          description = "Publish a bounded pruned v2 snapshot stream for ${name} at `/snapshot/v2/pruned/<timestamp>` while keeping `/snapshot/v2/<timestamp>`, the in-memory graph, and PostgreSQL unpruned. Defaults to `true` on `mainnet` and `mutinynet` (26,000 channels / 6,500 nodes, leaving delta-churn headroom below hashbrown 0.13.2's 28,671-channel / 7,167-node in-place rehash ceiling for memory-bounded LDK/RGS clients) and `false` on `regtest` and `signet`. `/snapshot/v2` and `/snapshot/v2/pruned` are independent streams: moving a client with a persisted `NetworkGraph` between them requires resetting its persisted graph and RGS sync timestamp to `0`. Setting `false` omits all `RAPID_GOSSIP_SYNC_SERVER_PRUNE_*` variables even when other pruning options remain set, retires `/snapshot/v2/pruned` with HTTP `404` on the next snapshot cycle, and clears pruning tables on pure dual-endpoint hosts (hosts upgraded from single-endpoint pruning `f9fa15d` keep a 42-day legacy `/snapshot/v2` drain until `symlinks/snapshot_stats.json` reports `drain_active: false`, and must keep a pruning-capable package until then or follow the rollback runbook in `specs/architecture.md`). Downgrading `package` to `f9fa15d` or upstream `7958856` causes HTTP `404` on `/snapshot/v2/pruned` until upgraded back or clients move to `/snapshot/v2` with a graph reset.";
        };

        maxChannels = mkOption {
          type = types.nullOr types.ints.positive;
          default = if prunedByDefault then 26000 else null;
          description = "Maximum channels kept in each published pruned snapshot (`/snapshot/v2/pruned`) when pruning is enabled, or `null` for unbounded. Defaults to `26000` on `mainnet` and `mutinynet`, and `null` on `regtest` and `signet`.";
        };

        maxNodes = mkOption {
          type = types.nullOr (types.ints.between 2 2147483647);
          default = if prunedByDefault then 6500 else null;
          description = "Maximum distinct nodes kept in each published pruned snapshot (`/snapshot/v2/pruned`) when pruning is enabled (at least 2), or `null` for unbounded. Defaults to `6500` on `mainnet` and `mutinynet`, and `null` on `regtest` and `signet`.";
        };

        minCapacitySats = mkOption {
          type = types.ints.unsigned;
          default = 0;
          description = "Minimum funding capacity in satoshis for non-pinned channels when pruning is enabled (`0` disables the capacity floor). Channels incident to `pinnedNodes` bypass this floor.";
        };

        pinnedNodes = mkOption {
          type = types.listOf (types.strMatching "0[23][0-9a-f]{64}");
          default = [ ];
          example = [ "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798" ];
          description = "Compressed 66-hex secp256k1 node public keys whose public bidirectional channels bypass `minCapacitySats` and rank ahead of non-pinned channels and nodes during pruning. Nix validates 66-hex compressed format (`02`/`03` prefix) while `rapid-gossip-sync-server` validates the secp256k1 curve point at startup (exiting `1` on an off-curve key). May stay configured when `pruning.enable = false` so disabling pruning is a single-line toggle.";
        };

        hysteresisBps = mkOption {
          type = types.ints.between 0 10000;
          default = 2000;
          description = "Capacity bonus in basis points (`0` to `10000`) granted to incumbent channels and nodes during pruning to prevent boundary flapping. Defaults to `2000` (+20%).";
        };

        disableGraceSecs = mkOption {
          type = types.ints.unsigned;
          default = 86400;
          description = "Seconds an incumbent channel disabled in both directions keeps active priority before being demoted behind active channels during pruning. Defaults to `86400` (24 hours).";
        };

        checkUtxoSpentness = mkOption {
          type = types.bool;
          default = false;
          description = "Check whether candidate funding outpoints remain unspent via `bitcoind` confirmed-only BIP-64 `/rest/getutxos/` before building `/snapshot/v2/pruned` (active only when `pruning.enable = true`, requiring `passthru.tender-stack.utxoSpentnessCheck = true`; may stay `true` with `pruning.enable = false` so disabling pruning stays a one-line edit; `/snapshot/v2` stays unfiltered). No `txindex` is required. Cold backfill reads roughly 22.5 to 30 GB of raw blocks once on mainnet (bounded at 2,000 blocks and 60 s per cycle), sharing Bitcoin Core's 16-connection / 16-thread HTTP server limit over one keep-alive connection per cycle. RGS sets `utxo_check_degraded` on preflight or genesis failures, sweep errors, backfill or refresh transport errors, or a mass-spend breaker trip (keeping cached exclusions and unverified channels eligible); per-block `/rest/block/` 404, 500, or timeout errors only back off `backfill_attempts` (visible via `utxo_needs_backfill_channels`). Defaults to `false`.";
        };

        utxoRecheckSecs = mkOption {
          type = types.ints.unsigned;
          default = 21600;
          description = "Seconds before re-checking `Unspent` or `Excluded` channel funding outputs when `pruning.checkUtxoSpentness` is true (`0` re-checks on every tip-hash change). Defaults to `21600` (6 hours).";
        };

        utxoExclusionDelayBlocks = mkOption {
          type = types.ints.positive;
          default = 72;
          description = "Confirmed blocks a channel funding output must remain freshly observed absent before `txid` refresh and exclusion from `/snapshot/v2/pruned` (at least `1`). Defaults to `72` to match BOLT #7 and give live spliced channels time to propagate `splice_locked` and new announcements.";
        };

        utxoMaxNewAbsentPct = mkOption {
          type = types.ints.between 1 100;
          default = 5;
          description = "Maximum percentage (`1` to `100`) of eligible channels newly observed absent in one sweep (once more than 10 are newly absent) before the mass-spend breaker withholds new absences and `txid` refreshes for that cycle. Setting `100` disables the percentage breaker. To release a genuine wave exceeding the cap, confirm the `bitcoind` endpoint and chain, set `100` until the backfill backlog drains and one `utxoRecheckSecs` window elapses, then restore `5`. Defaults to `5`.";
        };
      };

      snapshotInterval = mkOption {
        type = types.enum [
          3600
          7200
          10800
          14400
          21600
          28800
          43200
          86400
        ];
        default = 10800;
        description = "Seconds between RGS snapshot generations (an hourly divisor of 86,400 so 00:00 UTC is always a snapshot slot). Defaults to `10800` (3 hours); set `3600` (1 hour) to match `ldk-node`'s hourly RGS poll interval on hosts with enough PostgreSQL headroom.";
      };

      enableV1 = mkOption {
        type = types.bool;
        default = false;
        description = "Generate legacy RGS v1 snapshots and root symlinks alongside v2. Disabled by default (including when `http.enable = false`) because `rgs-${name}-http` and `services.tender-stack.proxy` serve `/snapshot/v2/...` only, saving one third of serialization CPU, snapshot writes, and symlink inodes. Enable only when an external HTTP server serves v1 clients.";
      };

      boundSymlinksToScope = mkOption {
        type = types.bool;
        default =
          cfg.${name}.http.enable
          || (
            (config.services.tender-stack.proxy.enable or false)
            && (config.services.tender-stack.proxy.rgs.${name}.enable or false)
          );
        defaultText = literalMD "`true` when served by `rgs-${name}-http` or `services.tender-stack.proxy.rgs.${name}`, otherwise `false`";
        description = "Emit timestamp symlinks only for `0.bin`, `<reference>.bin`, and the finite delta window (`max_finite_scope`, e.g. 768 h at 10,800 s interval -> 770 symlinks per variant, or 512 h at 3,600 s -> 514 symlinks per variant, instead of linking back to 2022-01-01). Requires the serving HTTP server to fall back to `<variant>/0.bin` for older or unaligned timestamps (built into `rgs-${name}-http` and `services.tender-stack.proxy`). External proxies leaving this `false` incur unbounded symlink growth from 2022-01-01 even at the default 10,800 s interval because symlink granularity is always 3,600 s (about 175k peak inodes across `v2/` and `v2/pruned/`, with roughly 1.4M daily metadata ops at 10,800 s and 4.2M at 3,600 s) until they add `0.bin` fallback and opt in.";
      };

      freshnessCheck.maxAge = mkOption {
        type = types.ints.positive;
        default = cfg.${name}.snapshotInterval + 3600;
        defaultText = literalExpression "config.services.tender-stack.rgs.${name}.snapshotInterval + 3600";
        description = "Maximum age in seconds of `symlinks/update_time.txt` before `rgs-${name}-freshness-check.service` fails. Must exceed `snapshotInterval`; the default leaves a 1 h margin (`14400` at `10800` s, `7200` at `3600` s). Initial-sync and dual-endpoint transition grace keep at least a 4 h (`14400` s) floor.";
      };

      http.enable = mkOption {
        type = types.bool;
        default = true;
        description = "Run `rgs-${name}-http.service` (nginx) to serve `/var/lib/rgs-${name}/symlinks` over plain HTTP, falling back to `<variant>/0.bin` for missing 1-to-10-digit timestamps. Disable when an external reverse proxy serves that directory directly via group `rgs-${name}` and maps `/snapshot/v2/<timestamp>` (1 to 10 ASCII digits) to `symlinks/v2/<timestamp>.bin` with fallback to `symlinks/v2/0.bin`, and `/snapshot/v2/pruned/<timestamp>` to `symlinks/v2/pruned/<timestamp>.bin` with fallback to `symlinks/v2/pruned/0.bin` (returning HTTP `404` when pruned `0.bin` is absent). External proxies should configure that `0.bin` fallback before opting into a 3,600 s snapshot interval, enabling bounded symlinks, or rolling back to a 10,800 s binary.";
      };

      bitcoind.remote = remoteBitcoind.option {
        withUser = false;
        withPasswordFile = false;
        description = "Connect to a remote unpruned bitcoind REST endpoint over IPv4 instead of enabling local `services.tender-stack.bitcoind.${name}`.";
      };

      backup = postgresql.backupOptions "rgs-${name}-postgresql";
    }
  ) networks;

  config = {
    services.tender-stack.bitcoind = mapAttrs (_: _: {
      enable = true;
      rest.enable = true;
    }) localEnabled;

    systemd.services = mkMerge [
      (mkMerge (map (p: p.services) (attrValues postgres)))

      (mapAttrs' (
        name: network:
        let
          user = "rgs-${name}";
          remote = cfg.${name}.bitcoind.remote;
        in
        nameValuePair user {
          description = "Rapid gossip sync server for ${name}";
          wantedBy = [ "multi-user.target" ];
          wants = [
            "${user}-postgresql.service"
          ]
          ++ optionals (remote == null) [ "bitcoind-${name}.service" ];
          after = [
            "${user}-postgresql.service"
          ]
          ++ optionals (remote == null) [ "bitcoind-${name}.service" ];
          environment =
            let
              p = cfg.${name}.pruning;
            in
            {
              RAPID_GOSSIP_SYNC_SERVER_NETWORK = network.rgsNetwork;
              RAPID_GOSSIP_SYNC_SERVER_DB_HOST = postgres.${name}.socketDir;
              RAPID_GOSSIP_SYNC_SERVER_DB_USER = user;
              RAPID_GOSSIP_SYNC_SERVER_DB_NAME = user;
              # RGS lowercases it, so it must be lowercase already.
              RAPID_GOSSIP_SYNC_SERVER_CACHES_PATH = "/var/lib/${user}";
              RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = toString cfg.${name}.snapshotInterval;
              BITCOIN_REST_DOMAIN = if remote != null then remote.address else "127.0.0.1";
              BITCOIN_REST_PORT = toString (
                if remote != null then remote.port else config.services.tender-stack.bitcoind.${name}.rpc.port
              );
              LN_PEERS = concatStringsSep "," cfg.${name}.peers;
            }
            // optionalAttrs (supportsConfigurableInterval name) {
              RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600";
            }
            // optionalAttrs (!cfg.${name}.enableV1) {
              RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1 = "false";
            }
            // optionalAttrs cfg.${name}.boundSymlinksToScope {
              RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE = "true";
            }
            // optionalAttrs p.enable (
              {
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_HYSTERESIS_BPS = toString p.hysteresisBps;
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_DISABLE_GRACE_SECS = toString p.disableGraceSecs;
              }
              // optionalAttrs (p.maxChannels != null) {
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_CHANNELS = toString p.maxChannels;
              }
              // optionalAttrs (p.maxNodes != null) {
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_NODES = toString p.maxNodes;
              }
              // optionalAttrs (p.minCapacitySats > 0) {
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_MIN_CAPACITY_SATS = toString p.minCapacitySats;
              }
              // optionalAttrs (p.pinnedNodes != [ ]) {
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_PINNED_NODES = concatStringsSep "," p.pinnedNodes;
              }
              // optionalAttrs p.checkUtxoSpentness {
                RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS = "true";
                RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS = toString p.utxoRecheckSecs;
                RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS = toString p.utxoExclusionDelayBlocks;
                RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT = toString p.utxoMaxNewAbsentPct;
              }
            );
          serviceConfig = hardening // {
            ExecStart = "${cfg.${name}.package}/bin/rapid-gossip-sync-server";
            User = user;
            StateDirectory = user;
            StateDirectoryMode = "0750";
            RuntimeDirectory = user;
            RuntimeDirectoryMode = "0750";
            # Freshness check reads this directory's mtime as the initial-sync clock; restart preserves it across crash-loops.
            RuntimeDirectoryPreserve = "restart";
            # Snapshots are readable by the group, for whatever serves them.
            UMask = "0027";
            Restart = "always";
            RestartSec = restartSec;
            # A line per symlink step and per link, each generation: past journald's rate limit.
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
            InaccessiblePaths = config.services.tender-stack.internal.localResolverPaths;
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        }
      ) httpEnabled)

      (mapAttrs' (
        name: _:
        let
          user = "rgs-${name}";
        in
        nameValuePair "${user}-freshness-check" {
          description = "Check that ${user}'s snapshots are fresh";
          # Never starts RGS when stopped; fails immediately instead.
          requisite = [ "${user}.service" ];
          after = [ "${user}.service" ];
          path = [ pkgs.coreutils ] ++ optionals cfg.${name}.pruning.enable [ pkgs.gnugrep ];
          serviceConfig = hardening // {
            Type = "oneshot";
            ExecStart = freshnessCheck name;
            DynamicUser = true;
            SupplementaryGroups = [ user ];
            PrivateUsers = true;
            PrivateNetwork = true;
            IPAddressDeny = "any";
            RestrictAddressFamilies = "none";
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        }
      ) enabled)
    ];

    systemd.timers = mkMerge [
      (mkMerge (map (p: p.timers) (attrValues postgres)))

      (mapAttrs' (
        name: _:
        let
          user = "rgs-${name}";
        in
        nameValuePair "${user}-freshness-check" {
          description = "Snapshot freshness check for ${user}";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*:0/30";
            Unit = "${user}-freshness-check.service";
          };
        }
      ) enabled)
    ];

    services.tender-stack.internal = {
      maskLocalResolvers = mkIf (enabled != { }) true;
      backupDirectories = mkMerge (map (p: p.backupDirectories) (attrValues postgres));
      # RGS's state is 0750 to rgs-<network>, which no cluster's user can traverse.
      stateDirectories =
        concatMap (p: p.stateDirectories) (attrValues postgres)
        ++ map (name: "/var/lib/rgs-${name}") (attrNames enabled);
    };

    environment.systemPackages = concatMap (p: p.packages) (attrValues postgres);

    assertions =
      concatMap (
        name:
        let
          p = cfg.${name}.pruning;
          uniquePinned = unique p.pinnedNodes;
          usesConfigurableInterval =
            (mod cfg.${name}.snapshotInterval 10800 != 0)
            || !cfg.${name}.enableV1
            || cfg.${name}.boundSymlinksToScope;
        in
        optionals cfg.${name}.http.enable (
          listener.assertions {
            cfg = cfg.${name};
            firewallEnabled = config.networking.firewall.enable;
            path = "services.tender-stack.rgs.${name}";
            server = "rgs-${name}-http";
          }
        )
        ++ [
          {
            assertion = cfg.${name}.http.enable || cfg.${name}.firewall.interfaces == [ ];
            message = "services.tender-stack.rgs.${name}.firewall.interfaces names interfaces, but http.enable is off: enable http.enable or clear firewall.interfaces.";
          }
          {
            assertion =
              cfg.${name}.bitcoind.remote == null || !address.isIPv6 cfg.${name}.bitcoind.remote.address;
            message = "services.tender-stack.rgs.${name}.bitcoind.remote.address does not support IPv6 (lightning-block-sync 0.1.0 omits brackets in its HTTP Host header): supply an IPv4 address.";
          }
          {
            assertion =
              cfg.${name}.bitcoind.remote != null || config.services.tender-stack.bitcoind.${name}.prune == null;
            message = "services.tender-stack.rgs.${name} requires an unpruned bitcoind to verify historical channel funding blocks: unset services.tender-stack.bitcoind.${name}.prune.";
          }
          {
            assertion = cfg.${name}.freshnessCheck.maxAge > cfg.${name}.snapshotInterval;
            message = "services.tender-stack.rgs.${name}.freshnessCheck.maxAge (${
              toString cfg.${name}.freshnessCheck.maxAge
            }) must exceed services.tender-stack.rgs.${name}.snapshotInterval (${
              toString cfg.${name}.snapshotInterval
            }); set freshnessCheck.maxAge above ${toString cfg.${name}.snapshotInterval}.";
          }
          {
            assertion = !usesConfigurableInterval || supportsConfigurableInterval name;
            message = "services.tender-stack.rgs.${name}.package does not support configurable snapshot interval, v1 suppression, or bounded symlinks (requires passthru.tender-stack.configurableInterval): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.${name}.snapshotInterval = 10800, enableV1 = true, and boundSymlinksToScope = false.";
          }
          {
            assertion =
              !p.enable
              || (
                (cfg.${name}.package.tender-stack.snapshotPruning or false == true)
                && (cfg.${name}.package.tender-stack.dualEndpoints or false == true)
              );
            message = "services.tender-stack.rgs.${name}.package does not support dual-endpoint snapshot pruning (requires passthru.tender-stack.snapshotPruning and passthru.tender-stack.dualEndpoints): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.${name}.pruning.enable = false (which retires /snapshot/v2/pruned with HTTP 404; hosts upgraded from single-endpoint pruning within 42 days must keep a pruning-capable package until drain_active is false, or follow the rollback procedure in specs/architecture.md).";
          }
          {
            assertion = !p.enable || p.maxChannels != null || p.maxNodes != null || p.minCapacitySats > 0;
            message = "services.tender-stack.rgs.${name}.pruning.enable is true without any pruning limit: set maxChannels, maxNodes, or minCapacitySats > 0, or set services.tender-stack.rgs.${name}.pruning.enable = false.";
          }
          {
            assertion = !p.enable || p.maxNodes == null || builtins.length uniquePinned <= p.maxNodes;
            message = "services.tender-stack.rgs.${name}.pruning.pinnedNodes lists ${toString (builtins.length uniquePinned)} distinct nodes, exceeding services.tender-stack.rgs.${name}.pruning.maxNodes (${toString p.maxNodes}): raise maxNodes or remove pinnedNodes entries.";
          }
          {
            assertion = !p.enable || builtins.length p.pinnedNodes == builtins.length uniquePinned;
            message = "services.tender-stack.rgs.${name}.pruning.pinnedNodes contains duplicate public keys: keep each node public key at most once.";
          }
          {
            assertion =
              !p.enable
              || !p.checkUtxoSpentness
              || ((cfg.${name}.package.tender-stack.utxoSpentnessCheck or false) == true);
            message = "services.tender-stack.rgs.${name}.package does not support UTXO spentness checking (requires passthru.tender-stack.utxoSpentnessCheck): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.${name}.pruning.checkUtxoSpentness = false.";
          }
        ]
      ) (attrNames enabled)
      ++ concatMap (p: p.assertions) (attrValues postgres);

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (name: _: listener.rules cfg.${name}) httpEnabled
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
