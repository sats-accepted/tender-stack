# Spec: specs/architecture.md: a regtest network from the modules, with staging's LSP, a payer node, and the credentials a harness reads written out.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    concatStringsSep
    escapeShellArg
    getExe
    getExe'
    mkEnableOption
    mkIf
    mkOption
    optionalString
    replicate
    types
    ;

  cfg = config.services.tender-stack.regtest;
  hardening = import ../hardening.nix;
  address = import ../address.nix lib;
  lsp = config.services.tender-stack.ldk-server.regtest;
  vss = config.services.tender-stack.vss-server.regtest;
  localTarget =
    c:
    let
      host =
        if address.isWildcard c.bindAddress then
          if address.isIPv6 c.bindAddress then "::1" else "127.0.0.1"
        else
          c.bindAddress;
    in
    address.formatHostPort host c.port;
  bitcoind = config.services.bitcoind.regtest;
  inherit (config.services.tender-stack.bitcoind.regtest) rpc;

  password = "regtest";
  passwordFile = "/etc/regtest/rpc-password";

  # BIP39's test vectors for entropy 0x00 x32 and 0xff x32.
  mnemonics = {
    lsp = concatStringsSep " " (replicate 23 "abandon" ++ [ "art" ]);
    payer = concatStringsSep " " (replicate 23 "zoo" ++ [ "vote" ]);
  };
  # The node id ldk-server derives from mnemonics.lsp.
  lspId = "032713c3f0458d32aa5eeacb5b86e52e9ff64fc96bad34842598f2f909cd337071";

  open = cfg.firewall.interfaces != [ ];
  listener = {
    bindAddress = if open then "0.0.0.0" else "127.0.0.1";
    inherit (cfg) firewall;
  };

  octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  ipv4 = "${octet}(\\.${octet}){3}";

  lspGrpc = lsp.grpc.port;

  ports = {
    lspGrpc = 13537;
    payerP2p = 29735;
    payerGrpc = 23536;
    payerGrpcForward = 23537;
  };

  chainCalls = [
    "estimatesmartfee"
    "getbestblockhash"
    "getblock"
    "getblockchaininfo"
    "getblockcount"
    "getblockhash"
    "getblockheader"
    "getmempoolentry"
    "getmempoolinfo"
    "getnetworkinfo"
    "getrawmempool"
    "getrawtransaction"
    "gettxout"
    "sendrawtransaction"
    "submitpackage"
    "testmempoolaccept"
  ];

  walletCalls = [
    "createwallet"
    "getbalance"
    "getbalances"
    "getnewaddress"
    "gettransaction"
    "getwalletinfo"
    "listunspent"
    "listwallets"
    "loadwallet"
    "sendmany"
    "sendtoaddress"
  ];

  payerDir = "/var/lib/regtest-payer";
  payerConfig = pkgs.writeText "regtest-payer.toml" (
    ''
      [node]
      network = "regtest"
      listening_addresses = ["${listener.bindAddress}:${toString ports.payerP2p}"]
      grpc_service_address = "127.0.0.1:${toString ports.payerGrpc}"
      alias = "regtest-payer"
      # With an alias and no announcement addresses, ldk-node would announce the listening one (specs/upstream-evidence.md).
      announcement_addresses = []
      enable_zero_fee_commitments = true
      [storage.disk]
      dir_path = "${payerDir}"
      [log]
      level = "Info"
      log_to_file = false
      [bitcoind]
      rpc_address = "127.0.0.1:${toString rpc.port}"
      rpc_user = "payer"
      rpc_password = "${password}"
    ''
    # A build with LSPS2 service refuses a config without the section; the payer serves none.
    + optionalString (lsp.package.tender-stack.lsps2Service or false) ''
      [liquidity.lsps2_service]
      advertise_service = false
      channel_opening_fee_ppm = 0
      channel_over_provisioning_ppm = 0
      min_channel_opening_fee_msat = 0
      min_channel_lifetime = 0
      max_client_to_self_delay = 0
      min_payment_size_msat = 0
      max_payment_size_msat = 0
      client_trusts_lsp = false
      disable_client_reserve = false
    ''
    # The fork's splice keys make this one required.
    +
      optionalString
        (
          (lsp.package.tender-stack.lsps2Service or false) && (lsp.package.tender-stack.lsps2Splice or false)
        )
        ''
          existing_client_buys = "open"
        ''
  );

  # The admin API listens on loopback alone (specs/ldk-server-fork.md); this carries it to `listener`.
  forward = name: listen: target: {
    "regtest-${name}-grpc" = {
      description = "Forwarder to the ${name}'s admin API";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = hardening // {
        ExecStart = "${getExe pkgs.socat} TCP-LISTEN:${toString listen},bind=${listener.bindAddress},fork,reuseaddr TCP:127.0.0.1:${toString target}";
        DynamicUser = true;
        Restart = "always";
        PrivateUsers = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };
  };

  cli = getExe' lsp.package "ldk-server-cli";
  bitcoinCli = "${getExe' bitcoind.package "bitcoin-cli"} -regtest -rpcport=${toString rpc.port} -rpccookiefile=${rpc.cookieFile}";
in
{
  imports = [ ../backups.nix ];

  options.services.tender-stack.regtest = {
    enable = mkEnableOption "a regtest network from the modules: bitcoind with its wallet, Esplora, the LSP's LDK Server on the LSPS2 schedule from specs/ldk-server-fork.md, a payer LDK Server, RGS and VSS, with fixed public seeds and a fixed public RPC password";

    firewall.interfaces = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "eth0" ];
      description = "Interfaces the network is reached on. Empty, every service listens on loopback alone; otherwise on every IPv4 address, with these interfaces admitting each service's port.";
    };

    rpcAllowFrom = mkOption {
      type = types.listOf (types.strMatching "${ipv4}(/([12]?[0-9]|3[0-2]))?");
      default = [ ];
      example = [ "10.0.2.2" ];
      description = "IPv4 addresses or subnets bitcoind's RPC accepts besides loopback, as `services.tender-stack.bitcoind.regtest.rpc.allowFrom`. Needed while `firewall.interfaces` is set.";
    };

    exportDirectory = mkOption {
      type = types.pathWith {
        inStore = false;
        absolute = true;
      };
      default = "/run/regtest";
      description = "Directory the network's credentials and node ids are written to, and `ready` last, once every service answers.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = open == (cfg.rpcAllowFrom != [ ]);
        message = "services.tender-stack.regtest.firewall.interfaces and services.tender-stack.regtest.rpcAllowFrom go together: set both, or neither.";
      }
      {
        assertion = config.services.tender-stack.rgs.regtest.http.enable;
        message = "services.tender-stack.regtest requires services.tender-stack.rgs.regtest.http.enable to be true: regtest-export waits on rgs-regtest-http.service.";
      }
    ];

    environment.etc."regtest/rpc-password".text = password;

    # A fresh chain has no fee estimates, and Core's wallet refuses to send without them or a fallback.
    services.bitcoind.regtest.extraCmdlineOptions = [ "-fallbackfee=0.0001" ];

    services.tender-stack = {
      internal.stateDirectories = [
        payerDir
        "/var/lib/private/regtest-payer"
      ];
      bitcoind.regtest = {
        enable = true;
        package = pkgs.bitcoind;
        wallet = true;
        rpc = {
          bind = mkIf open [ "0.0.0.0" ];
          allowFrom = cfg.rpcAllowFrom;
          users = {
            harness = {
              inherit passwordFile;
              calls =
                chainCalls
                ++ walletCalls
                ++ [
                  "generateblock"
                  "generatetoaddress"
                  "generatetodescriptor"
                ];
            };
            payer = {
              inherit passwordFile;
              calls = chainCalls;
            };
          };
        };
      };

      esplora.regtest = listener // {
        enable = true;
      };

      ldk-server.regtest = listener // {
        enable = true;
        alias = "regtest-lsp";
        rpc = { inherit passwordFile; };
        # Staging's terms; the splice options keep the module's defaults, as staging's do.
        lsps2 = {
          # On, so a package without LSPS2 service fails the assertion (specs/ldk-server-fork.md) instead of dropping the terms.
          enable = true;
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };

      rgs.regtest = listener // {
        enable = true;
        peers = [ "${lspId}@127.0.0.1:${toString lsp.port}" ];
      };

      vss-server.regtest = listener // {
        enable = true;
      };
    };

    networking.firewall.interfaces = lib.genAttrs cfg.firewall.interfaces (_: {
      allowedTCPPorts = [
        rpc.port
        ports.lspGrpc
        ports.payerP2p
        ports.payerGrpcForward
      ];
    });

    systemd.tmpfiles.rules = [
      "d /var/lib/ldk-server-regtest 0700 ldk-server-regtest ldk-server-regtest - -"
      "f /var/lib/ldk-server-regtest/keys_mnemonic 0600 ldk-server-regtest ldk-server-regtest - ${mnemonics.lsp}"
    ];

    systemd.services =
      forward "lsp" ports.lspGrpc lspGrpc
      // forward "payer" ports.payerGrpcForward ports.payerGrpc
      // {
        regtest-payer = {
          description = "The regtest network's payer, an LDK Server node";
          wantedBy = [ "multi-user.target" ];
          wants = [ "bitcoind-regtest.service" ];
          after = [ "bitcoind-regtest.service" ];
          # ldk-server reads `keys_mnemonic` from its storage directory, else writes a random one (ba5c446 ldk-server/src/util/entropy.rs:20-48).
          preStart = ''
            [ -e keys_mnemonic ] || printf '%s\n' '${mnemonics.payer}' > keys_mnemonic
          '';
          serviceConfig = hardening // {
            Type = "notify";
            ExecStart = "${getExe' lsp.package "ldk-server"} ${payerConfig}";
            DynamicUser = true;
            StateDirectory = "regtest-payer";
            WorkingDirectory = payerDir;
            Restart = "always";
            RestartSec = 5;
            PrivateUsers = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        };

        regtest-export = {
          description = "Writes the regtest network's credentials and node ids";
          wantedBy = [ "multi-user.target" ];
          after = [
            "bitcoind-regtest.service"
            "esplora-regtest.service"
            "ldk-server-regtest.service"
            "regtest-payer.service"
            "rgs-regtest-http.service"
            "vss-server-regtest.service"
          ];
          path = [
            pkgs.curl
            pkgs.jq
          ];
          serviceConfig = hardening // {
            Type = "oneshot";
            RemainAfterExit = true;
            TimeoutStartSec = "10min";
            # A shared directory's files belong to the host's user, so cp sets each mode (the node's, less this umask) and nothing chmods.
            UMask = "0022";
            # Root, to read both nodes' 0700 state and to write a directory a host may share in.
            CapabilityBoundingSet = [ "CAP_DAC_OVERRIDE" ];
            ExecStartPre = "+${getExe' pkgs.coreutils "env"} HOME=/var/empty ${getExe' pkgs.coreutils "mkdir"} -p ${escapeShellArg cfg.exportDirectory}";
            ReadWritePaths = [ "-${cfg.exportDirectory}" ];
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
          };
          script = ''
            set -euo pipefail
            out=${escapeShellArg cfg.exportDirectory}
            rm -f "$out/ready"
            until ${bitcoinCli} getblockchaininfo > /dev/null 2>&1; do sleep 0.2; done
            # electrs serves nothing during initial block download, which Core enters at each start until its tip is under 24 h old.
            if [ "$(${bitcoinCli} getblockchaininfo | jq .initialblockdownload)" = true ]; then
              ${bitcoinCli} generatetodescriptor 1 'raw(51)' > /dev/null
            fi
            until curl -gsf http://${localTarget config.services.tender-stack.esplora.regtest}/blocks/tip/height > /dev/null; do sleep 0.2; done
            until curl -gsf -o /dev/null http://${localTarget vss}/metrics; do sleep 0.2; done
            until curl -gs -o /dev/null http://${localTarget config.services.tender-stack.rgs.regtest}/; do sleep 0.2; done
            for node in lsp:/var/lib/ldk-server-regtest:${toString lspGrpc} payer:${payerDir}:${toString ports.payerGrpc}; do
              IFS=: read -r name dir port <<< "$node"
              until [ -s "$dir/tls.crt" ] && [ -s "$dir/regtest/macaroons/admin.macaroon" ]; do sleep 0.2; done
              mkdir -p "$out/$name"
              until ${cli} -b "127.0.0.1:$port" -t "$dir/tls.crt" -m "$(< "$dir/regtest/macaroons/admin.macaroon")" get-node-info > "$out/$name/node-info.json"; do sleep 0.2; done
              cp --remove-destination "$dir/tls.crt" "$dir/regtest/macaroons/admin.macaroon" "$out/$name/"
              jq -r .node_id "$out/$name/node-info.json" > "$out/$name/node-id"
            done
            date +%s > "$out/ready"
          '';
        };
      };
  };
}
