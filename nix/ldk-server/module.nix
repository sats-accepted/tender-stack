# Spec 05: the LSP's Lightning node, LDK Server serving LSPS2, one per network over services.lsp.bitcoind's RPC.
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
    getExe'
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
  package = packages.${pkgs.stdenv.hostPlatform.system}.ldk-server;
  toml = pkgs.formats.toml { };

  # The mainnet defaults (9735, 3536) plus 30000 or 10000, as RGS's ports.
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
  };

  enabled = filterAttrs (name: _: cfg.${name}.enable) networks;

  user = name: "ldk-server-${name}";
  stateDir = name: "/var/lib/${user name}";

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
    toml.generate "${user name}.toml" {
      node = {
        network = network.lsNetwork;
        listening_addresses = [ "${c.bindAddress}:${toString c.port}" ];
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
        inbound_splice_min_depth = l.inboundSpliceMinDepth;
        outbound_splice_min_depth = l.outboundSpliceMinDepth;
        splice_fallback = l.spliceFallback;
      };
    };

  start =
    name: network:
    pkgs.writeShellScript "${user name}-start" ''
      LDK_SERVER_BITCOIND_RPC_PASSWORD=$(< "$CREDENTIALS_DIRECTORY/rpc-password")
      export LDK_SERVER_BITCOIND_RPC_PASSWORD
      exec ${getExe package} ${configFile name network}
    '';

  # Reads the admin macaroon and TLS certificate from the node's state, so it runs as the node's user.
  cli =
    name: network:
    pkgs.writeShellScriptBin "ldk-server-cli-${name}" ''
      exec ${getExe' pkgs.util-linux "runuser"} -u ${user name} -- \
        ${getExe' package "ldk-server-cli"} --config ${configFile name network} "$@"
    '';

  u32 = types.ints.u32;
  msat = types.ints.unsigned;
in
{
  imports = [
    {
      options.services.lsp.ldk-server = mapAttrs (
        _: network:
        listener.options {
          bindAddress = "IPv4 address the node takes Lightning peers on. It is never announced.";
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
    enable = mkEnableOption "the LSP's Lightning node for ${name}, serving LSPS2 JIT channels, over services.lsp.bitcoind.${name}'s RPC, which it enables";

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
      passwordHMAC = mkOption {
        type = types.strMatching "[0-9a-f]+\\$[0-9a-f]{64}";
        description = "The node's bitcoind RPC user `${user name}`, as `<salt>$<hmac>` (spec 02). It lands in the Nix store.";
      };
      passwordFile = mkOption {
        type = types.pathWith {
          inStore = false;
          absolute = true;
        };
        example = "/run/secrets/ldk-server-${name}-rpc-password";
        description = "File holding the password behind `rpc.passwordHMAC`, readable by root; the unit loads it as a credential.";
      };
    };

    lsps2 = {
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
      inboundSpliceMinDepth = mkOption {
        type = u32;
        default = 1;
        description = "`inbound_splice_min_depth`: confirmations before `splice_locked` for a splice the LSP adds nothing to.";
      };
      outboundSpliceMinDepth = mkOption {
        type = u32;
        default = 0;
        description = "`outbound_splice_min_depth`: confirmations before `splice_locked` for a splice the LSP adds inputs or outputs to. At 0 it cannot be fee-bumped by RBF.";
      };
      spliceFallback = mkOption {
        type = types.enum [
          "fail_payment"
          "open_channel"
        ];
        default = "fail_payment";
        description = "`splice_fallback`: a buy that cannot splice into the client's channel fails, or opens a second channel.";
      };
    };
  }) networks;

  config = {
    services.lsp.bitcoind = mapAttrs (name: _: {
      enable = true;
      rpc.users.${user name} = {
        inherit (cfg.${name}.rpc) passwordHMAC;
        calls = calls name;
      };
    }) enabled;

    systemd.services = mapAttrs' (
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
          LoadCredential = "rpc-password:${cfg.${name}.rpc.passwordFile}";
          Restart = "always";
          RestartSec = 30;
          # A core dump would hold the seed.
          LimitCORE = 0;
          PrivateUsers = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
        };
      }
    ) enabled;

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
          assertion = c.lsps2.minPaymentSizeMsat <= c.lsps2.maxPaymentSizeMsat;
          message = "services.lsp.ldk-server.${name}.lsps2.minPaymentSizeMsat is above maxPaymentSizeMsat, so no payment can buy a channel: lower the minimum or raise the maximum.";
        }
      ]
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
