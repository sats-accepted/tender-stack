# Spec 05: the LSP's Lightning node, LDK Server serving LSPS2 when its build does, one per network over services.lsp.bitcoind's RPC.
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
    filter
    filterAttrs
    genAttrs
    getExe'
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
    types
    ;

  cfg = config.services.lsp.ldk-server;
  hardening = import ../hardening.nix;
  listener = import ../listener.nix lib;
  # A capability the package declares in passthru.lsp; one without it counts as upstream's.
  has = name: capability: cfg.${name}.package.lsp.${capability} or false == true;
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

  user = name: "ldk-server-${name}";
  stateDir = name: "/var/lib/${user name}";
  autoPassword = filterAttrs (name: _: cfg.${name}.rpc.passwordFile == null) enabled;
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

  # The RPC password is absent: it arrives in the environment, from a credential.
  configFile =
    name: network:
    let
      c = cfg.${name};
      l = c.lsps2;
    in
    toml.generate "${user name}.toml" (
      {
        node = {
          network = network.lsNetwork;
          listening_addresses = [ (listener.hostPort c) ];
          grpc_service_address = "127.0.0.1:${toString network.grpcPort}";
          enable_zero_fee_commitments = true;
        }
        # Otherwise ldk-node announces the listening address; without an alias it refuses the empty list.
        // optionalAttrs (c.alias != null) {
          inherit (c) alias;
          announcement_addresses = [ ];
        }
        // optionalAttrs (c.rgsServerUrl != null) { rgs_server_url = c.rgsServerUrl; };
        storage.disk.dir_path = stateDir name;
        log = {
          level = "Info";
          log_to_file = false;
        };
        bitcoind = {
          rpc_address = "127.0.0.1:${toString config.services.lsp.bitcoind.${name}.rpc.port}";
          rpc_user = user name;
        };
      }
      // optionalAttrs l.enable {
        liquidity.lsps2_service = {
          advertise_service = false;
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
    );

  start =
    name: network:
    pkgs.writeShellScript "${user name}-start" ''
      LDK_SERVER_BITCOIND_RPC_PASSWORD=$(< "$CREDENTIALS_DIRECTORY/rpc-password")
      export LDK_SERVER_BITCOIND_RPC_PASSWORD
      exec ${cfg.${name}.package}/bin/ldk-server ${configFile name network}
    '';

  # Reads the admin macaroon and TLS certificate from the node's state, so it runs as the node's user.
  cli =
    name: network:
    pkgs.writeShellScriptBin "ldk-server-cli-${name}" ''
      exec ${getExe' pkgs.util-linux "runuser"} -u ${user name} -- \
        ${getExe' cfg.${name}.package "ldk-server-cli"} --config ${configFile name network} "$@"
    '';

  u32 = types.ints.u32;
  msat = types.ints.unsigned;

  # Null omits the key, leaving the build's own default.
  spliceOptions =
    name:
    builtins.listToAttrs (
      map (
        k:
        nameValuePair k.option (mkOption {
          type = types.nullOr k.type;
          default = if splices name then k.default else null;
          defaultText = literalMD "`${builtins.toJSON k.default}` if `package` declares `passthru.lsp.lsps2Service` and `lsps2Splice`, else null";
          description = "`${k.key}`: ${k.description} The fork's key: set it only with a package that declares `passthru.lsp.lsps2Splice`. Null leaves it out.";
        })
      ) spliceKeys
    );
in
{
  imports = [
    {
      options.services.lsp.ldk-server = mapAttrs (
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

  options.services.lsp.ldk-server = mapAttrs (name: _: {
    enable = mkEnableOption "the LSP's Lightning node for ${name}, serving LSPS2 JIT channels when its package does, over services.lsp.bitcoind.${name}'s RPC, which it enables";

    package = mkOption {
      type = types.package;
      default = config.services.lsp.internal.packages.ldk-server;
      defaultText = literalMD "this flake's `packages.ldk-server`, or built from `pkgs` when `services.lsp.useVersionLockedPkgs` is false";
      description = "LDK Server for ${name}, run as its `bin/ldk-server` and `bin/ldk-server-cli`. The default is the fork's, built with LSPS2 service and taking the fork's splice keys, which upstream lacks; `packages.ldk-server-upstream` serves no LSPS2. A build declares both in `passthru.lsp.lsps2Service` and `passthru.lsp.lsps2Splice`, and one without them counts as upstream's without LSPS2.";
    };

    alias = mkOption {
      type = types.nullOr (types.strMatching ".{1,32}");
      default = null;
      description = "Node alias in gossip. Without one the node cannot announce a channel.";
    };

    rgsServerUrl = mkOption {
      type = types.nullOr (types.strMatching "https?://.+");
      default = null;
      example = "http://127.0.0.1:38011/snapshot/v2/";
      description = "Rapid gossip sync server the node takes its graph from. Unset, it takes gossip from its peers and verifies it over RPC.";
    };

    rpc = {
      passwordFile = mkOption {
        type = types.nullOr (
          types.pathWith {
            inStore = false;
            absolute = true;
          }
        );
        default = null;
        example = "/run/secrets/ldk-server-${name}-rpc-password";
        description = "File holding the password of the node's bitcoind RPC user `${user name}`, readable by root; the unit loads it as a credential, and bitcoind derives the user's HMAC from it (spec 02). When null, `${passwordUnit name}.service` generates a 32-byte random hex password once at `/var/lib/${passwordUnit name}/password` (mode 0600 inside a 0700 state directory).";
      };
    };

    lsps2 = {
      enable = mkOption {
        type = types.bool;
        default = has name "lsps2Service";
        defaultText = literalMD "whether `package` declares `passthru.lsp.lsps2Service`";
        description = "Serve LSPS2 JIT channels, writing `[liquidity.lsps2_service]`. It must match the package: a build with LSPS2 service refuses a config without the section, and one without it ignores the section. Off, no other `lsps2` option is read.";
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
    }
    // spliceOptions name;
  }) networks;

  config = {
    services.lsp.bitcoind = mapAttrs (name: _: {
      enable = true;
      rpc.users.${user name} = {
        passwordFile = passwordFile name;
        calls = calls name;
      };
    }) enabled;

    systemd.services = mkMerge [
      (mapAttrs' (
        name: network:
        nameValuePair (user name) {
          description = "The LSP's Lightning node on ${name}";
          wantedBy = [ "multi-user.target" ];
          wants = [ "bitcoind-${name}.service" ];
          after = [ "bitcoind-${name}.service" ];
          serviceConfig = hardening // {
            Type = "notify";
            ExecStart = start name network;
            User = user name;
            Group = user name;
            StateDirectory = user name;
            StateDirectoryMode = "0700";
            LoadCredential = "rpc-password:${passwordFile name}";
            Restart = "always";
            RestartSec = 30;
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
    ];

    environment.systemPackages = mapAttrsToList cli enabled;

    assertions = concatMap (
      name:
      let
        c = cfg.${name};
      in
      listener.assertions {
        cfg = c;
        firewallEnabled = config.networking.firewall.enable;
        path = "services.lsp.ldk-server.${name}";
        server = user name;
      }
      ++ [
        {
          assertion = !c.lsps2.enable || has name "lsps2Service";
          message = "services.lsp.ldk-server.${name}.lsps2.enable is on, but package does not declare passthru.lsp.lsps2Service, and a build without LSPS2 ignores the section: use packages.ldk-server, or turn lsps2.enable off.";
        }
        {
          assertion = c.lsps2.enable || !has name "lsps2Service";
          message = "services.lsp.ldk-server.${name}.lsps2.enable is off, but package serves LSPS2 (passthru.lsp.lsps2Service), and such a build refuses a config without [liquidity.lsps2_service]: turn lsps2.enable on with its schedule, or use packages.ldk-server-upstream.";
        }
        {
          assertion = !c.lsps2.enable || c.lsps2.minPaymentSizeMsat <= c.lsps2.maxPaymentSizeMsat;
          message = "services.lsp.ldk-server.${name}.lsps2.minPaymentSizeMsat is above maxPaymentSizeMsat, so no payment can buy a channel: lower the minimum or raise the maximum.";
        }
        {
          assertion = !c.lsps2.enable || !splices name || c.lsps2.existingClientBuys != null;
          message = "services.lsp.ldk-server.${name}.lsps2.existingClientBuys is null, but package takes the fork's splice keys (passthru.lsp.lsps2Splice), and such a build refuses a config without `existing_client_buys`: set it.";
        }
        {
          assertion =
            !c.lsps2.enable || !c.lsps2.clientTrustsLsp || c.lsps2.existingClientBuys != "splice_or_fail";
          message = "services.lsp.ldk-server.${name}.lsps2.existingClientBuys is \"splice_or_fail\" with clientTrustsLsp on, which rules out every splice, so the build refuses it: set existingClientBuys to \"splice_or_open\" or \"open\", or turn clientTrustsLsp off.";
        }
      ]
      ++ map (k: {
        assertion = !c.lsps2.enable || c.lsps2.${k.option} == null || splices name;
        message = "services.lsp.ldk-server.${name}.lsps2.${k.option} is set, but package does not declare passthru.lsp.lsps2Splice, and a build without the fork's splice keys refuses `${k.key}`: unset it, or use packages.ldk-server.";
      }) spliceKeys
    ) (attrNames enabled);

    networking.firewall.interfaces = mkMerge (
      mapAttrsToList (name: _: listener.rules cfg.${name}) enabled
    );

    users = {
      users = genAttrs (map user (attrNames enabled)) (name: {
        isSystemUser = true;
        group = name;
      });
      groups = genAttrs (map user (attrNames enabled)) (_: { });
    };
  };
}
