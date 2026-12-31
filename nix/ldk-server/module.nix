# Spec: specs/ldk-server-fork.md: the LSP's Lightning node, LDK Server serving LSPS2 when lsps2.enable is on, one per network over services.tender-stack.bitcoind's RPC.
{
  config,
  lib,
  options,
  pkgs,
  utils,
  ...
}:
let
  inherit (lib)
    attrNames
    concatMap
    concatStringsSep
    escapeShellArg
    filter
    filterAttrs
    genAttrs
    getExe
    getExe'
    hasSuffix
    literalMD
    mapAttrs
    mapAttrs'
    mapAttrsToList
    match
    mkEnableOption
    mkMerge
    mkOption
    mkOptionDefault
    nameValuePair
    optionalAttrs
    optionals
    toLower
    types
    ;

  cfg = config.services.tender-stack.ldk-server;
  hardening = import ../hardening.nix;
  address = import ../address.nix lib;
  listener = import ../listener.nix lib;
  remoteBitcoind = import ../remote-bitcoind.nix lib;
  # A capability the package declares in passthru.tender-stack; one without it counts as upstream's.
  has = name: capability: cfg.${name}.package.tender-stack.${capability} or false == true;
  # The splice keys live in the LSPS2 section, so they need its service too.
  splices = name: has name "lsps2Service" && has name "lsps2Splice";

  spliceKeys = [
    {
      option = "inboundSpliceMinDepth";
      key = "inbound_splice_min_depth";
      type = types.ints.u32;
      default = 1;
      description = "confirmations before `splice_locked` for a splice the client adds inputs or outputs to. At 0 the client cannot fee-bump such a splice by RBF.";
    }
    {
      option = "existingClientBuys";
      key = "existing_client_buys";
      type = types.enum [
        "open"
        "splice_or_fail"
        "splice_or_open"
      ];
      default = "splice_or_fail";
      description = "a buy from a client that already has a channel: `splice_or_fail` splices it into the channel or fails it back, `splice_or_open` opens a channel beside it instead of failing, `open` always opens one beside it.";
    }
  ];
  toml = pkgs.formats.toml { };

  # Mainnet's 9735/3536 plus 10000 (regtest), 30000 (mutinynet), 40000 (testnet4), 50000 (signet).
  networks = {
    # A custom signet: LDK knows it as signet.
    mutinynet = {
      lsNetwork = "signet";
      p2pPort = 39735;
      grpcPort = 33536;
    };
    regtest = {
      lsNetwork = "regtest";
      p2pPort = 19735;
      grpcPort = 13536;
    };
    testnet4 = {
      lsNetwork = "testnet4";
      p2pPort = 49735;
      grpcPort = 43536;
    };
    signet = {
      lsNetwork = "signet";
      p2pPort = 59735;
      grpcPort = 53536;
    };
  };

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;
  localEnabled = filterAttrs (name: _: cfg.${name}.bitcoind.remote == null) enabled;
  utxoPoolEnabled = filterAttrs (name: _: cfg.${name}.utxoPool.enable) enabled;

  user = name: "ldk-server-${name}";
  stateDir = name: "/var/lib/${user name}";
  utxoPoolUnit = name: "tender-stack-utxo-pool-${name}";
  utxoPoolStateDir = name: "/var/lib/${utxoPoolUnit name}";
  autoPassword = filterAttrs (
    name: _: cfg.${name}.rpc.passwordFile == null && cfg.${name}.bitcoind.remote == null
  ) enabled;
  passwordUnit = name: "${user name}-rpc-password";
  passwordFile =
    name:
    if cfg.${name}.rpc.passwordFile != null then
      cfg.${name}.rpc.passwordFile
    else
      "/var/lib/${passwordUnit name}/password";

  generatePassword =
    name:
    pkgs.writeShellScript (passwordUnit name) ''
      set -euo pipefail
      file="$STATE_DIRECTORY/password"
      if [ -e "$file" ] && [ ! -f "$file" ]; then
        echo "$file is not a regular file" >&2
        exit 1
      fi
      if [ ! -s "$file" ]; then
        od -An -N32 -tx1 /dev/urandom | tr -d ' \n' > "$file.new"
        len=$(wc -c < "$file.new")
        if [ "$len" -ne 64 ]; then
          echo "$file.new: expected 64 bytes, got $len" >&2
          exit 1
        fi
        sync "$file.new"
        mv -fT "$file.new" "$file"
        sync "$STATE_DIRECTORY"
      fi
    '';

  # ldk-node's RPC calls; the last two verify P2P gossip, which an RGS source replaces.
  calls =
    name:
    [
      "estimatesmartfee"
      "getblock"
      "getblockchaininfo"
      "getblockheader"
      "getmempoolentry"
      "getmempoolinfo"
      "getnetworkinfo"
      "getrawmempool"
      "getrawtransaction"
      "sendrawtransaction"
      "submitpackage"
    ]
    ++ optionals (cfg.${name}.rgsServerUrl == null) [
      "getblockhash"
      "gettxout"
    ];

  socketAddressType = types.addCheck types.str address.isSocketAddress // {
    description = "Lightning SocketAddress (ipv4:port, [ipv6]:port, v3 .onion:port, or hostname:port)";
  };
  isDnsSocketAddress =
    s:
    let
      plain = match "^([^:]+):([1-9][0-9]{0,4})$" s;
    in
    plain != null
    && (
      let
        host = builtins.elemAt plain 0;
      in
      !address.isIPv4 host && !(hasSuffix ".onion" (toLower host)) && address.isDnsHostname host
    );

  expectedSanToken =
    h:
    if address.isIPv4 h then
      "ip address:${h}"
    else if address.isIPv6 h then
      "ip address:${address.expandIPv6 h}"
    else
      "dns:${toLower h}";

  # ldk-server does not regenerate tls.crt while both tls.crt and tls.key exist (ldk-server/src/util/tls.rs:59-61).
  checkTls =
    name:
    pkgs.writeShellScript "${user name}-tls-check" ''
      set -euo pipefail
      cert=${escapeShellArg "${stateDir name}/tls.crt"}
      key=${escapeShellArg "${stateDir name}/tls.key"}
      if [ ! -f "$cert" ]; then
        exit 0
      fi
      ext=$(${getExe pkgs.openssl} x509 -in "$cert" -noout -ext subjectAltName)
      declare -A have=()
      while IFS= read -r line; do
        case "$line" in
          *"Subject Alternative Name"*) continue ;;
        esac
        IFS=',' read -r -a entries <<< "$line"
        for entry in "''${entries[@]}"; do
          tok="''${entry#"''${entry%%[![:space:]]*}"}"
          tok="''${tok%"''${tok##*[![:space:]]}"}"
          if [ -n "$tok" ]; then
            have["''${tok,,}"]=1
          fi
        done
      done <<< "$ext"
      missing=()
      ${concatStringsSep "\n" (
        map (h: ''
          if [ -z "''${have[${escapeShellArg (expectedSanToken h)}]:-}" ]; then
            missing+=(${escapeShellArg h})
          fi
        '') cfg.${name}.grpc.tlsHosts
      )}
      if [ "''${#missing[@]}" -gt 0 ]; then
        echo "${user name}: $cert is missing configured SAN(s): ''${missing[*]}" >&2
        echo "Stop ${user name}.service, remove $cert and $key, and start ${user name}.service to regenerate." >&2
        exit 1
      fi
    '';

  # The RPC password is absent: it arrives in the environment, from a credential.
  configFile =
    name: network:
    let
      c = cfg.${name};
      l = c.lsps2;
      u = c.utxoPool;
    in
    toml.generate "${user name}.toml" (
      {
        node = {
          network = network.lsNetwork;
          listening_addresses = [ (listener.hostPort c) ];
          grpc_service_address = "127.0.0.1:${toString c.grpc.port}";
          enable_zero_fee_commitments = c.zeroFeeCommitments;
        }
        # Otherwise ldk-node announces the listening address; without an alias it refuses the empty list.
        // optionalAttrs (c.alias != null) {
          inherit (c) alias;
          announcement_addresses = c.announcementAddresses;
        }
        // optionalAttrs (c.rgsServerUrl != null) { rgs_server_url = c.rgsServerUrl; };
        storage.disk.dir_path = stateDir name;
        log = {
          level = c.logLevel;
          log_to_file = false;
        };
        bitcoind =
          if c.bitcoind.remote != null then
            {
              rpc_address = address.formatHostPort c.bitcoind.remote.address c.bitcoind.remote.port;
              rpc_user = c.bitcoind.remote.user;
            }
          else
            {
              rpc_address = "127.0.0.1:${toString config.services.tender-stack.bitcoind.${name}.rpc.port}";
              rpc_user = user name;
            };
      }
      // optionalAttrs (c.grpc.tlsHosts != [ ]) {
        tls.hosts = c.grpc.tlsHosts;
      }
      // optionalAttrs l.enable {
        liquidity.lsps2_service = {
          advertise_service = l.advertiseService;
          channel_opening_fee_ppm = l.openingFeePpm;
          min_channel_opening_fee_msat = l.minOpeningFeeMsat;
          min_payment_size_msat = l.minPaymentSizeMsat;
          max_payment_size_msat = l.maxPaymentSizeMsat;
          channel_over_provisioning_ppm = l.overProvisioningPpm;
          min_channel_lifetime = l.minChannelLifetime;
          max_client_to_self_delay = l.maxClientToSelfDelay;
          client_trusts_lsp = l.clientTrustsLsp;
          disable_client_reserve = l.disableClientReserve;
        }
        // builtins.listToAttrs (
          map (k: nameValuePair k.key l.${k.option}) (filter (k: l.${k.option} != null) spliceKeys)
        );
      }
      // optionalAttrs (u.enable && u.targetUtxoSats != null && u.maxFeeRateSatPerVb != null) {
        wallet.utxo_split = {
          enabled = true;
          min_utxo_count = u.minUtxoCount;
          target_utxo_count = u.targetUtxoCount;
          target_utxo_sats = u.targetUtxoSats;
          max_fee_rate_sat_per_vb = u.maxFeeRateSatPerVb;
          max_total_fee_sats = u.maxTotalFeeSats;
          max_daily_fee_sats = u.maxDailyFeeSats;
          allow_split_last_confirmed_coin = u.allowSplitLastConfirmedCoin;
        };
      }
    );

  start =
    name: network:
    let
      c = cfg.${name};
    in
    pkgs.writeShellScript "${user name}-start" ''
      set -euo pipefail
      LDK_SERVER_BITCOIND_RPC_PASSWORD=$(< "$CREDENTIALS_DIRECTORY/rpc-password")
      if [ -z "$LDK_SERVER_BITCOIND_RPC_PASSWORD" ]; then
        echo "${user name}: rpc-password credential is empty" >&2
        exit 1
      fi
      export LDK_SERVER_BITCOIND_RPC_PASSWORD
      ${lib.optionalString (c.lsps2.enable && c.lsps2.requireTokenFile != null) ''
        LDK_SERVER_LSPS2_REQUIRE_TOKEN=$(< "$CREDENTIALS_DIRECTORY/lsps2-require-token")
        if [ -z "$LDK_SERVER_LSPS2_REQUIRE_TOKEN" ]; then
          echo "${user name}: lsps2-require-token credential is empty" >&2
          exit 1
        fi
        export LDK_SERVER_LSPS2_REQUIRE_TOKEN
      ''}
      exec ${c.package}/bin/ldk-server ${configFile name network}
    '';

  # Reads the admin macaroon and TLS certificate from the node's state, so it runs as the node's user.
  cli =
    name: network:
    let
      command = "${getExe' cfg.${name}.package "ldk-server-cli"} --config ${configFile name network}";
    in
    pkgs.writeShellScriptBin "ldk-server-cli-${name}" ''
      set -euo pipefail
      uid=$(${getExe' pkgs.coreutils "id"} -u)
      if [ "$uid" -eq 0 ]; then
        exec ${getExe' pkgs.coreutils "env"} -i HOME=/var/empty \
          ${getExe' pkgs.util-linux "runuser"} -u ${user name} -- ${command} "$@"
      fi
      caller=$(${getExe' pkgs.coreutils "id"} -un)
      if [ "$caller" = ${user name} ]; then
        exec ${command} "$@"
      fi
      echo "ldk-server-cli-${name}: run as root or ${user name}" >&2
      exit 1
    '';

  exportSeed =
    name:
    pkgs.writeShellScriptBin "ldk-server-export-seed-${name}" ''
      set -euo pipefail
      if [ "$#" -ne 0 ]; then
        echo "ldk-server-export-seed-${name}: takes no arguments" >&2
        exit 2
      fi
      if [ "$(${getExe' pkgs.coreutils "id"} -u)" -ne 0 ]; then
        echo "ldk-server-export-seed-${name}: run as root" >&2
        exit 1
      fi
      if [ -t 1 ]; then
        echo "ldk-server-export-seed-${name}: refusing to write seed to a terminal; pipe to age/gpg or redirect with umask 077" >&2
        exit 1
      fi
      exec ${getExe' pkgs.coreutils "env"} -i HOME=/var/empty \
        ${getExe' pkgs.util-linux "runuser"} -u ${user name} -- \
        ${getExe' pkgs.coreutils "cat"} ${stateDir name}/keys_mnemonic
    '';

  u32 = types.ints.u32;
  msat = types.ints.unsigned;
  secretFileType =
    types.addCheck (types.pathWith {
      inStore = false;
      absolute = true;
    }) (p: !lib.hasInfix "%" (toString p))
    // {
      description = "absolute path outside /nix/store without '%'";
    };

  # Null omits the key, leaving the build's own default.
  spliceOptions =
    name:
    builtins.listToAttrs (
      map (
        k:
        nameValuePair k.option (mkOption {
          type = types.nullOr k.type;
          default = if splices name then k.default else null;
          defaultText = literalMD "`${builtins.toJSON k.default}` if `package` declares `passthru.tender-stack.lsps2Service` and `lsps2Splice`, else null";
          description = "`${k.key}`: ${k.description} The fork's key: set it only with a package that declares `passthru.tender-stack.lsps2Splice`. Null leaves it out.";
        })
      ) spliceKeys
    );
in
{
  imports = [
    ../backups.nix
    {
      options.services.tender-stack.ldk-server = mapAttrs (
        _: network:
        listener.options {
          bindAddress = "IPv4 or IPv6 address the node takes Lightning peers on. It is never announced.";
          port = {
            default = network.p2pPort;
            description = "Port the node takes Lightning peers on.";
          };
          interfaces = "Interfaces whose firewall admits `port`.";
        }
      ) networks;
    }
  ];

  options.services.tender-stack.ldk-server = mapAttrs (name: network: {
    enable = mkEnableOption "the LSP's Lightning node for ${name}, defaulting to upstream LDK Server without LSPS2 unless `lsps2.enable` is true, over services.tender-stack.bitcoind.${name}'s RPC (enabled automatically when `bitcoind.remote` is unset)";

    package = mkOption {
      type = types.package;
      default =
        if cfg.${name}.lsps2.enable then
          config.services.tender-stack.internal.packages.ldk-server
        else
          config.services.tender-stack.internal.packages.ldk-server-upstream;
      defaultText = literalMD "`packages.ldk-server` when `lsps2.enable` is true, else `packages.ldk-server-upstream` (or built from `pkgs` when `services.tender-stack.useVersionLockedPkgs` is false)";
      description = "LDK Server for ${name}, run as its `bin/ldk-server` and `bin/ldk-server-cli`. Defaults to the LSPS2 fork build when `lsps2.enable` is true, and to `packages.ldk-server-upstream` otherwise. A build declares capabilities in `passthru.tender-stack` (`lsps2Service`, `lsps2Splice`, `lsps2FundingCoins`, `lsps2RequireToken`); one without them counts as upstream's without LSPS2.";
    };

    alias = mkOption {
      type = types.nullOr (types.strMatching ".{1,32}");
      default = null;
      description = "Node alias in gossip. Without one the node cannot announce a channel.";
    };

    announcementAddresses = mkOption {
      type = types.listOf socketAddressType;
      default = [ ];
      example = [ "203.0.113.10:9735" ];
      description = "Public P2P socket addresses announced in gossip (`ipv4:port`, `[ipv6]:port`, v3 `.onion:port`, or `hostname:port`). Requires `alias`.";
    };

    zeroFeeCommitments = mkOption {
      type = types.bool;
      default = true;
      description = "`node.enable_zero_fee_commitments`: negotiate zero-fee commitments with peers that support them.";
    };

    logLevel = mkOption {
      type = types.enum [
        "Off"
        "Error"
        "Warn"
        "Info"
        "Debug"
        "Trace"
      ];
      default = "Info";
      description = "`log.level`: log verbosity sent to the journal.";
    };

    grpc = {
      port = mkOption {
        type = types.port;
        default = network.grpcPort;
        description = "Loopback port for the gRPC admin API (`node.grpc_service_address`).";
      };
      tlsHosts = mkOption {
        type = types.listOf (types.either address.ipType address.dnsHostnameType);
        default = [ ];
        example = [ "lsp.example.test" ];
        description = "Extra DNS hostnames or IPv4/non-link-local IPv6 SANs for the generated gRPC TLS certificate (`tls.hosts`). Adding a host while `tls.crt` already exists fails start until `tls.crt` and `tls.key` are removed.";
      };
    };

    rgsServerUrl = mkOption {
      type = types.nullOr (types.strMatching "https?://.+");
      default = null;
      example = "http://127.0.0.1:38011/snapshot/v2/";
      description = "Rapid gossip sync server the node takes its graph from. Unset, it takes gossip from its peers and verifies it over RPC.";
    };

    rpc = {
      passwordFile = mkOption {
        type = types.nullOr secretFileType;
        default = null;
        example = "/run/secrets/ldk-server-${name}-rpc-password";
        description = "File outside `/nix/store` without `%` holding the password of the node's bitcoind RPC user (`${user name}` locally, or `bitcoind.remote.user` when `bitcoind.remote` is set), readable by root; the unit loads it via `LoadCredential`. When `bitcoind.remote` is set, this option must be non-null and no generator unit is created. Otherwise, when null, `${passwordUnit name}.service` generates a 32-byte random hex password once at `/var/lib/${passwordUnit name}/password` (mode 0600 inside a 0700 state directory), and local bitcoind derives the user's HMAC from it.";
      };
    };

    bitcoind.remote = remoteBitcoind.option {
      withUser = true;
      withPasswordFile = false;
      description = "Connect to a remote bitcoind over IPv4 HTTP Basic Auth JSON-RPC instead of enabling local `services.tender-stack.bitcoind.${name}`. Uses `rpc.passwordFile`, which must be set.";
    };

    lsps2 = {
      enable = mkEnableOption "LSPS2 JIT channels, writing `[liquidity.lsps2_service]` and defaulting `package` to the LSPS2 fork build";
      advertiseService = mkOption {
        type = types.bool;
        default = false;
        description = "`advertise_service`: advertise LSPS2 service support in node announcements.";
      };
      openingFeePpm = mkOption {
        type = u32;
        description = "`channel_opening_fee_ppm`: the opening fee's share of the payment, in millionths.";
      };
      minOpeningFeeMsat = mkOption {
        type = msat;
        description = "`min_channel_opening_fee_msat`: the opening fee's floor.";
      };
      minPaymentSizeMsat = mkOption {
        type = msat;
        description = "`min_payment_size_msat`: the smallest payment a JIT channel or splice is bought for.";
      };
      maxPaymentSizeMsat = mkOption {
        type = msat;
        description = "`max_payment_size_msat`: the largest payment a JIT channel or splice is bought for.";
      };
      overProvisioningPpm = mkOption {
        type = u32;
        description = "`channel_over_provisioning_ppm`: capacity added beyond the forwarded amount, in millionths of it.";
      };
      minChannelLifetime = mkOption {
        type = u32;
        default = 4320;
        description = "`min_channel_lifetime`: blocks after confirmation the LSP promises to keep the channel open.";
      };
      maxClientToSelfDelay = mkOption {
        type = u32;
        default = 1440;
        description = "`max_client_to_self_delay`: the largest `to_self_delay` the client may ask for, in blocks.";
      };
      clientTrustsLsp = mkOption {
        type = types.bool;
        default = false;
        description = "`client_trusts_lsp`: hold the funding transaction until the client has claimed the payment.";
      };
      disableClientReserve = mkOption {
        type = types.bool;
        default = true;
        description = "`disable_client_reserve`: let the client spend its whole balance.";
      };
      requireTokenFile = mkOption {
        type = types.nullOr secretFileType;
        default = null;
        example = "/run/secrets/ldk-server-${name}-lsps2-token";
        description = "File outside `/nix/store` without `%` holding the LSPS2 client authentication token (`LDK_SERVER_LSPS2_REQUIRE_TOKEN`), readable by root; the unit loads it via `LoadCredential` and refuses to start if empty. Requires a package that declares `passthru.tender-stack.lsps2RequireToken`. Null leaves LSPS2 open without token authentication.";
      };
    }
    // spliceOptions name;

    utxoPool = {
      enable = mkEnableOption "server-side `[wallet.utxo_split]` UTXO pool policy and the `tender-stack-utxo-pool-${name}` systemd timer for ${name} LSPS2 funding coins (mints least-privilege `utxo-split.macaroon` and runs `tender-stack utxo-pool` every `utxoPool.interval` as an unprivileged `DynamicUser`, automatically signing, broadcasting, and spending on-chain fees up to `maxDailyFeeSats`, default 250,000 sat/24h; set `utxoPool.dryRun = true` to preview before spending)";
      minUtxoCount = mkOption {
        type = types.ints.between 1 49;
        default = 4;
        description = "`[wallet.utxo_split].min_utxo_count`: minimum confirmed unlocked coins of at least `targetUtxoSats` before splitting (1 to 49).";
      };
      targetUtxoCount = mkOption {
        type = types.ints.between 2 50;
        default = 10;
        description = "`[wallet.utxo_split].target_utxo_count`: target confirmed unlocked coin count (2 to 50; must exceed `minUtxoCount`).";
      };
      targetUtxoSats = mkOption {
        type = types.nullOr (types.ints.between 10000 1000000000);
        default = null;
        example = 500000;
        description = "`[wallet.utxo_split].target_utxo_sats`: target value per internal split output in satoshis (10,000 to 1,000,000,000). Required when `utxoPool.enable` is true.";
      };
      maxFeeRateSatPerVb = mkOption {
        type = types.nullOr (types.ints.between 1 500);
        default = null;
        example = 25;
        description = "`[wallet.utxo_split].max_fee_rate_sat_per_vb`: maximum fee rate in sat/vB for a self-split (1 to 500). Required when `utxoPool.enable` is true.";
      };
      maxTotalFeeSats = mkOption {
        type = types.ints.between 500 10000000;
        default = 50000;
        description = "`[wallet.utxo_split].max_total_fee_sats`: maximum total fee in satoshis for a single self-split transaction (500 to 10,000,000).";
      };
      maxDailyFeeSats = mkOption {
        type = types.ints.between 500 50000000;
        default = 250000;
        description = "`[wallet.utxo_split].max_daily_fee_sats`: persisted rolling 24-hour fee budget in satoshis across self-splits (500 to 50,000,000; must be at least `maxTotalFeeSats`).";
      };
      allowSplitLastConfirmedCoin = mkOption {
        type = types.bool;
        default = false;
        description = "`[wallet.utxo_split].allow_split_last_confirmed_coin`: allow splitting when no separate confirmed coin remains for anchor reserves, accepting a bounded one-block confirmed-reserve gap for single-coin bootstrap. Keep false in steady state.";
      };
      interval = mkOption {
        type = types.strMatching "[1-9][0-9]*(s|m|h)";
        default = "5m";
        description = "How often `tender-stack-utxo-pool-${name}.timer` runs `tender-stack utxo-pool`, as `<n>s`, `<n>m` or `<n>h`.";
      };
      dryRun = mkOption {
        type = types.bool;
        default = false;
        description = "Pass `--dry-run` in `tender-stack-utxo-pool-${name}.service` so the scheduled timer previews split plans and estimated fees without signing, broadcasting, or spending fees (applies to the timer only; manual `tender-stack utxo-pool` still requires `--dry-run`).";
      };
    };
  }) networks;

  config = {
    services.tender-stack.bitcoind = mapAttrs (name: _: {
      enable = true;
      rpc.users.${user name} = {
        passwordFile = passwordFile name;
        calls = calls name;
      };
    }) localEnabled;

    systemd.services = mkMerge [
      (mapAttrs' (
        name: network:
        let
          c = cfg.${name};
          isRemote = c.bitcoind.remote != null;
        in
        nameValuePair (user name) {
          description = "The LSP's Lightning node on ${name}";
          wantedBy = [ "multi-user.target" ];
          wants = optionals (!isRemote) [ "bitcoind-${name}.service" ];
          after = optionals (!isRemote) [ "bitcoind-${name}.service" ];
          serviceConfig =
            hardening
            // {
              Type = "notify";
              ExecStart = start name network;
              User = user name;
              Group = user name;
              StateDirectory = user name;
              StateDirectoryMode = "0700";
              LoadCredential = [
                "rpc-password:${passwordFile name}"
              ]
              ++ optionals (c.lsps2.enable && c.lsps2.requireTokenFile != null) [
                "lsps2-require-token:${c.lsps2.requireTokenFile}"
              ];
              Restart = "always";
              RestartSec = 30;
              PrivateUsers = true;
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
              SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
            }
            // optionalAttrs (c.grpc.tlsHosts != [ ]) {
              ExecStartPre = checkTls name;
            };
        }
      ) enabled)
      (mapAttrs' (
        name: _:
        nameValuePair (passwordUnit name) {
          description = "Generate bitcoind RPC password for ${user name}";
          before = [
            "bitcoind-${name}.service"
            "${user name}.service"
          ];
          wantedBy = [ "bitcoind-${name}.service" ];
          requiredBy = [ "${user name}.service" ];
          restartIfChanged = false;
          path = [ pkgs.coreutils ];
          serviceConfig = hardening // {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = generatePassword name;
            DynamicUser = true;
            StateDirectory = passwordUnit name;
            StateDirectoryMode = "0700";
            PrivateUsers = true;
            PrivateNetwork = true;
            IPAddressDeny = "any";
            RestrictAddressFamilies = "none";
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        }
      ) autoPassword)
      (mapAttrs' (
        name: network:
        let
          c = cfg.${name};
          unit = utxoPoolUnit name;
          macaroonPath = "${stateDir name}/${network.lsNetwork}/macaroons/utxo-split.macaroon";
          tlsCertPath = "${stateDir name}/tls.crt";
        in
        nameValuePair unit {
          description = "Maintain the LSPS2 funding UTXO pool for ${user name}";
          after = [ "${user name}.service" ];
          unitConfig.ConditionPathExists = [
            macaroonPath
            tlsCertPath
          ];
          serviceConfig = hardening // {
            Type = "oneshot";
            ExecStart = utils.escapeSystemdExecArgs (
              [
                (getExe config.services.tender-stack.internal.packages.tender-stack)
                "utxo-pool"
                "--cli-bin"
                "${c.package}/bin/ldk-server-cli"
                "--base-url"
                "127.0.0.1:${toString c.grpc.port}"
                "--macaroon-file"
                "/run/credentials/${unit}.service/macaroon"
                "--tls-cert"
                "/run/credentials/${unit}.service/tls-cert"
                "--status-file"
                "${utxoPoolStateDir name}/last-run.json"
              ]
              ++ optionals c.utxoPool.dryRun [ "--dry-run" ]
            );
            DynamicUser = true;
            StateDirectory = unit;
            StateDirectoryMode = "0755";
            LoadCredential = [
              "macaroon:${macaroonPath}"
              "tls-cert:${tlsCertPath}"
            ];
            TimeoutStartSec = "30s";
            PrivateUsers = true;
            IPAddressDeny = "any";
            IPAddressAllow = "localhost";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
            ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        }
      ) utxoPoolEnabled)
    ];

    systemd.timers = mapAttrs' (
      name: _:
      nameValuePair (utxoPoolUnit name) {
        description = "Periodic LSPS2 funding UTXO pool check for ${user name}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnActiveSec = "60s";
          OnUnitActiveSec = cfg.${name}.utxoPool.interval;
          RandomizedDelaySec = "15s";
        };
      }
    ) utxoPoolEnabled;

    environment.systemPackages =
      mapAttrsToList cli enabled ++ mapAttrsToList (name: _: exportSeed name) enabled;

    assertions = concatMap (
      name:
      let
        c = cfg.${name};
      in
      listener.assertions {
        cfg = c;
        firewallEnabled = config.networking.firewall.enable;
        path = "services.tender-stack.ldk-server.${name}";
        server = user name;
      }
      ++ [
        {
          assertion = c.bitcoind.remote == null || c.rpc.passwordFile != null;
          message = "services.tender-stack.ldk-server.${name}.bitcoind.remote requires services.tender-stack.ldk-server.${name}.rpc.passwordFile: an auto-generated password cannot reach a remote bitcoind.";
        }
        {
          assertion = c.bitcoind.remote == null || !address.isIPv6 c.bitcoind.remote.address;
          message = "services.tender-stack.ldk-server.${name}.bitcoind.remote.address does not support IPv6 (vendored bitreq 0.3.8 passes bracketed hosts to lookup_host and unbracketed hosts to Host): supply an IPv4 address.";
        }
        {
          assertion =
            c.bitcoind.remote != null
            || c.rgsServerUrl != null
            || config.services.tender-stack.bitcoind.${name}.prune == null;
          message = "services.tender-stack.ldk-server.${name} requires an unpruned bitcoind when rgsServerUrl is unset (P2P gossip verification reads historical funding blocks): set rgsServerUrl or unset services.tender-stack.bitcoind.${name}.prune.";
        }
        {
          assertion = c.announcementAddresses == [ ] || c.alias != null;
          message = "services.tender-stack.ldk-server.${name}.announcementAddresses requires alias to be set: ldk-node refuses announcement_addresses without an alias.";
        }
        {
          assertion = builtins.length (filter isDnsSocketAddress c.announcementAddresses) <= 1;
          message = "services.tender-stack.ldk-server.${name}.announcementAddresses names more than one DNS hostname: BOLT #7 forbids announcing more than one type 5 DNS hostname.";
        }
        {
          assertion = !c.lsps2.enable || has name "lsps2Service";
          message = "services.tender-stack.ldk-server.${name}.lsps2.enable is on, but package does not declare passthru.tender-stack.lsps2Service, and a build without LSPS2 ignores the section: use packages.ldk-server, or turn lsps2.enable off.";
        }
        {
          assertion = c.lsps2.enable || !has name "lsps2Service";
          message = "services.tender-stack.ldk-server.${name}.lsps2.enable is off, but package serves LSPS2 (passthru.tender-stack.lsps2Service), and such a build refuses a config without [liquidity.lsps2_service]: set services.tender-stack.ldk-server.${name}.lsps2.enable = true for an existing LSPS2 node; switching an existing fork state directory to packages.ldk-server-upstream is untested and unsafe (specs/ldk-server-fork.md).";
        }
        {
          assertion = !c.lsps2.enable || c.lsps2.minPaymentSizeMsat <= c.lsps2.maxPaymentSizeMsat;
          message = "services.tender-stack.ldk-server.${name}.lsps2.minPaymentSizeMsat is above maxPaymentSizeMsat, so no payment can buy a channel: lower the minimum or raise the maximum.";
        }
        {
          assertion = !c.lsps2.enable || !splices name || c.lsps2.existingClientBuys != null;
          message = "services.tender-stack.ldk-server.${name}.lsps2.existingClientBuys is null, but package takes the fork's splice keys (passthru.tender-stack.lsps2Splice), and such a build refuses a config without `existing_client_buys`: set it.";
        }
        {
          assertion =
            !c.lsps2.enable || !c.lsps2.clientTrustsLsp || c.lsps2.existingClientBuys != "splice_or_fail";
          message = "services.tender-stack.ldk-server.${name}.lsps2.existingClientBuys is \"splice_or_fail\" with clientTrustsLsp on, which rules out every splice, so the build refuses it: set existingClientBuys to \"splice_or_open\" or \"open\", or turn clientTrustsLsp off.";
        }
        {
          assertion = !c.lsps2.enable || c.lsps2.requireTokenFile == null || has name "lsps2RequireToken";
          message = "services.tender-stack.ldk-server.${name}.lsps2.requireTokenFile is set, but package does not declare passthru.tender-stack.lsps2RequireToken, so the build ignores or rejects LDK_SERVER_LSPS2_REQUIRE_TOKEN: use packages.ldk-server (tag tender-lsp-6-coins-2 or newer), or unset requireTokenFile (warning: without a token, any peer can request LSPS2 liquidity and commit the LSP's confirmed coins).";
        }
        {
          assertion = !c.utxoPool.enable || c.lsps2.enable;
          message = "services.tender-stack.ldk-server.${name}.utxoPool.enable requires services.tender-stack.ldk-server.${name}.lsps2.enable = true: [wallet.utxo_split] and tender-stack-utxo-pool-${name}.timer maintain confirmed coins for LSPS2 opens and splices. Turn utxoPool.enable off, or set lsps2.enable = true only on a new node or an existing LSPS2 node (it switches package to packages.ldk-server; switching existing upstream state is unsupported, specs/ldk-server-fork.md).";
        }
        {
          assertion = !c.lsps2.enable || !c.utxoPool.enable || has name "lsps2FundingCoins";
          message = "services.tender-stack.ldk-server.${name}.utxoPool.enable is on, but package does not declare passthru.tender-stack.lsps2FundingCoins, so the build rejects [wallet.utxo_split]: use packages.ldk-server (tag tender-lsp-6-coins-2 or newer), or turn utxoPool.enable off.";
        }
        {
          assertion = !c.utxoPool.enable || c.utxoPool.targetUtxoSats != null;
          message = "services.tender-stack.ldk-server.${name}.utxoPool.targetUtxoSats is unset while utxoPool.enable is on (each split creates outputs of this size to fund concurrent LSPS2 buys): set targetUtxoSats (10000 to 1000000000 sat, e.g. 500000), or turn utxoPool.enable off.";
        }
        {
          assertion = !c.utxoPool.enable || c.utxoPool.maxFeeRateSatPerVb != null;
          message = "services.tender-stack.ldk-server.${name}.utxoPool.maxFeeRateSatPerVb is unset while utxoPool.enable is on (caps on-chain fee spending per split): set maxFeeRateSatPerVb (1 to 500 sat/vB, e.g. 25), or turn utxoPool.enable off.";
        }
        {
          assertion = !c.utxoPool.enable || c.utxoPool.targetUtxoCount > c.utxoPool.minUtxoCount;
          message = "services.tender-stack.ldk-server.${name}.utxoPool.targetUtxoCount (${toString c.utxoPool.targetUtxoCount}, range 2 to 50) must exceed minUtxoCount (${toString c.utxoPool.minUtxoCount}, range 1 to 49) so a split adds confirmed coins: raise targetUtxoCount or lower minUtxoCount.";
        }
        {
          assertion = !c.utxoPool.enable || c.utxoPool.maxDailyFeeSats >= c.utxoPool.maxTotalFeeSats;
          message = "services.tender-stack.ldk-server.${name}.utxoPool.maxDailyFeeSats (${toString c.utxoPool.maxDailyFeeSats}, range 500 to 50000000 sat) is below maxTotalFeeSats (${toString c.utxoPool.maxTotalFeeSats}, range 500 to 10000000 sat), so one split at the per-transaction cap would exceed the rolling 24-hour fee budget: raise maxDailyFeeSats or lower maxTotalFeeSats.";
        }
      ]
      ++ map (opt: {
        assertion =
          c.lsps2.enable
          ||
            options.services.tender-stack.ldk-server.${name}.lsps2.${opt}.highestPrio >= (mkOptionDefault null)
            .priority;
        message = "services.tender-stack.ldk-server.${name}.lsps2.${opt} is set while lsps2.enable is off: set services.tender-stack.ldk-server.${name}.lsps2.enable = true for an existing LSPS2 node, or remove it if this node has never run the fork; switching an existing fork state directory to packages.ldk-server-upstream is untested and unsafe (specs/ldk-server-fork.md).";
      }) (filter (k: k != "enable") (attrNames options.services.tender-stack.ldk-server.${name}.lsps2))
      ++ map (k: {
        assertion = !c.lsps2.enable || c.lsps2.${k.option} == null || splices name;
        message = "services.tender-stack.ldk-server.${name}.lsps2.${k.option} is set, but package does not declare passthru.tender-stack.lsps2Splice, and a build without the fork's splice keys refuses `${k.key}`: unset it, or use packages.ldk-server.";
      }) spliceKeys
    ) (attrNames enabled);

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (name: _: listener.rules cfg.${name}) enabled
    );

    services.tender-stack.internal.stateDirectories =
      map stateDir (attrNames enabled)
      ++ concatMap (name: [
        "/var/lib/${passwordUnit name}"
        "/var/lib/private/${passwordUnit name}"
      ]) (attrNames autoPassword)
      ++ concatMap (name: [
        (utxoPoolStateDir name)
        "/var/lib/private/${utxoPoolUnit name}"
      ]) (attrNames utxoPoolEnabled);

    users = {
      users = genAttrs (map user (attrNames enabled)) (name: {
        isSystemUser = true;
        group = name;
      });
      groups = genAttrs (map user (attrNames enabled)) (_: { });
    };
  };
}
