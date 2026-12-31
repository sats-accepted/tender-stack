# Spec: specs/architecture.md: operator profiles, defaults for a hardened host and for the services a node, a wallet backend or an LSP runs.
{
  config,
  lib,
  options,
  ...
}:
let
  inherit (lib)
    literalExpression
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    mkOverride
    optionalAttrs
    types
    ;

  cfg = config.services.tender-stack.profiles;
  hardened = cfg.hardenedHost;
  wallet = cfg.walletBackend;
  full = cfg.fullLsp;
  private = cfg.privateNode;
  routing = cfg.routingNode;

  # null on testnet4, which services.tender-stack.rgs does not declare.
  rgsOf = net: config.services.tender-stack.rgs.${net} or null;

  lspNetworks = [
    "mutinynet"
    "testnet4"
    "signet"
    "regtest"
  ];

  networkOption =
    networks:
    mkOption {
      type = types.enum networks;
      description = "The network the profile's services follow.";
    };

  rgsOptions = profile: enabledOn: text: {
    enable = mkOption {
      type = types.bool;
      default = enabledOn profile.network;
      defaultText = literalExpression text;
      description = "Run `services.tender-stack.rgs` for the profile's network. testnet4 has none.";
    };

    peers = mkOption {
      type = types.nullOr options.services.tender-stack.rgs.regtest.peers.type;
      default = null;
      description = "`services.tender-stack.rgs.<network>.peers`. Null keeps that option's default; regtest and signet have none.";
    };
  };

  backupDirOption = mkOption {
    inherit (options.services.tender-stack.vss-server.regtest.backup.directory) type;
    default = null;
    example = "/mnt/backup";
    description = "Directory on another disk under which each PostgreSQL cluster gets a POSIX backup repository. Setting it enables their backups.";
  };

  # A cluster's backup under `dir`; an S3 backup keeps its own repository.
  backup = dir: unit: type: {
    enable = mkDefault true;
    directory = mkIf (type == "posix") (mkDefault "${dir}/${unit}");
  };
in
{
  options.services.tender-stack.profiles = {
    hardenedHost.enable = mkEnableOption "host hardening defaults: the D-Bus restriction (specs/architecture.md) and kernel sysctls";

    privateNode = {
      enable = mkEnableOption "a private unannounced Lightning node: bitcoind and bare ldk-server without LSPS2";
      # mainnet waits for services.tender-stack.ldk-server.mainnet.
      network = networkOption lspNetworks;
    };

    routingNode = {
      enable = mkEnableOption "a public routing Lightning node: bitcoind and bare ldk-server with an alias and without LSPS2";
      network = networkOption lspNetworks;
      alias = mkOption {
        type = types.strMatching ".{1,32}";
        description = "`services.tender-stack.ldk-server.<network>.alias`.";
      };
      announcementAddresses = mkOption {
        inherit (options.services.tender-stack.ldk-server.regtest.announcementAddresses) type default;
        description = "`services.tender-stack.ldk-server.<network>.announcementAddresses`.";
      };
    };

    walletBackend = {
      enable = mkEnableOption "what an ldk-node wallet reaches: bitcoind, Esplora, VSS and, where it has public peers, RGS";
      network = networkOption ([ "mainnet" ] ++ lspNetworks);
      rgs =
        rgsOptions wallet (net: net == "mainnet" || net == "mutinynet")
          ''config.services.tender-stack.profiles.walletBackend.network == "mainnet" || config.services.tender-stack.profiles.walletBackend.network == "mutinynet"'';
      fulcrum.enable = mkEnableOption "Fulcrum for the profile's network";
      backupDir = backupDirOption;
    };

    fullLsp = {
      enable = mkEnableOption "the wallet backend and the LSP's node serving LSPS2";
      # mainnet waits for services.tender-stack.ldk-server.mainnet.
      network = networkOption lspNetworks;
      alias = mkOption {
        type = types.nullOr (types.strMatching ".{1,32}");
        default = null;
        description = "`services.tender-stack.ldk-server.<network>.alias`.";
      };
      announcementAddresses = mkOption {
        inherit (options.services.tender-stack.ldk-server.regtest.announcementAddresses) type default;
        description = "`services.tender-stack.ldk-server.<network>.announcementAddresses`.";
      };
      rgs = rgsOptions full (
        net: net == "mutinynet"
      ) ''config.services.tender-stack.profiles.fullLsp.network == "mutinynet"'';
      backupDir = backupDirOption;
      lsps2 = {
        advertiseService = mkOption {
          type = types.bool;
          default = false;
          description = "`services.tender-stack.ldk-server.<network>.lsps2.advertiseService`.";
        };
      }
      //
        lib.genAttrs
          [
            "openingFeePpm"
            "minOpeningFeeMsat"
            "minPaymentSizeMsat"
            "maxPaymentSizeMsat"
            "overProvisioningPpm"
          ]
          (
            name:
            mkOption {
              inherit (options.services.tender-stack.ldk-server.regtest.lsps2.${name}) type;
              description = "`services.tender-stack.ldk-server.<network>.lsps2.${name}`.";
            }
          );
    };
  };

  # Keys named by a profile's network sit under optionalAttrs: mkIf would still read `network` when the profile is off.
  config = mkMerge [
    (mkIf hardened.enable {
      services.tender-stack.security.dbusHideProcessInformation = mkDefault true;
      # 900: above nixpkgs' mkDefault on some of these, below a host's own setting.
      boot.kernel.sysctl = lib.mapAttrs (_: mkOverride 900) {
        "net.mptcp.enabled" = 0;
        "kernel.yama.ptrace_scope" = 2;
        "fs.protected_fifos" = 2;
        "fs.protected_regular" = 2;
        "fs.suid_dumpable" = 0;
        "kernel.core_pattern" = "|/bin/false";
        "net.ipv4.tcp_rfc1337" = 1;
        "dev.tty.ldisc_autoload" = 0;
        "kernel.kptr_restrict" = 2;
        "kernel.dmesg_restrict" = 1;
      };
    })

    {
      networking.firewall.enable = mkIf (
        private.enable || routing.enable || wallet.enable || full.enable
      ) (mkDefault true);

      services.tender-stack = {
        status.enable = mkIf (private.enable || routing.enable || wallet.enable || full.enable) (
          mkDefault true
        );

        bitcoind = mkMerge [
          (optionalAttrs private.enable { ${private.network}.enable = mkDefault true; })
          (optionalAttrs routing.enable { ${routing.network}.enable = mkDefault true; })
          (optionalAttrs wallet.enable { ${wallet.network}.enable = mkDefault true; })
        ];

        esplora = optionalAttrs wallet.enable { ${wallet.network}.enable = mkDefault true; };

        fulcrum = optionalAttrs wallet.enable {
          ${wallet.network}.enable = mkIf wallet.fulcrum.enable (mkDefault true);
        };

        vss-server = optionalAttrs wallet.enable {
          ${wallet.network} = {
            enable = mkDefault true;
            backup = mkIf (wallet.backupDir != null) (
              backup wallet.backupDir "vss-${wallet.network}-postgresql"
                config.services.tender-stack.vss-server.${wallet.network}.backup.type
            );
          };
        };

        rgs = optionalAttrs (wallet.enable && wallet.network != "testnet4") {
          ${wallet.network} = {
            enable = mkIf wallet.rgs.enable (mkDefault true);
            peers = mkIf (wallet.rgs.peers != null) (mkDefault wallet.rgs.peers);
            backup = mkIf (wallet.backupDir != null && (rgsOf wallet.network).enable) (
              backup wallet.backupDir "rgs-${wallet.network}-postgresql" (rgsOf wallet.network).backup.type
            );
          };
        };

        profiles.walletBackend = mkIf full.enable {
          enable = mkDefault true;
          network = mkDefault full.network;
          rgs = {
            enable = mkDefault full.rgs.enable;
            peers = mkDefault full.rgs.peers;
          };
          backupDir = mkDefault full.backupDir;
        };

        ldk-server = mkMerge [
          (optionalAttrs private.enable { ${private.network}.enable = mkDefault true; })
          # Without the fullLsp guard, both aliases collide in a merge error before the assertion can report.
          (optionalAttrs (routing.enable && !(full.enable && full.network == routing.network)) {
            ${routing.network} = {
              enable = mkDefault true;
              alias = mkDefault routing.alias;
              announcementAddresses = mkDefault routing.announcementAddresses;
            };
          })
          (optionalAttrs full.enable {
            ${full.network} =
              let
                node = config.services.tender-stack.ldk-server.${full.network};
              in
              {
                enable = mkDefault true;
                alias = mkDefault full.alias;
                announcementAddresses = mkDefault full.announcementAddresses;
                lsps2 = {
                  enable = mkDefault true;
                }
                # A definition left behind with lsps2 off would trip ldk-server's downgrade guard.
                // lib.mapAttrs (_: value: mkIf node.lsps2.enable (mkDefault value)) full.lsps2;
              };
          })
        ];
      };

      assertions = [
        {
          assertion = !(private.enable && routing.enable && private.network == routing.network);
          message = "services.tender-stack.profiles.privateNode and routingNode are both on one network, where there is one node: enable one, or set different networks.";
        }
        {
          assertion = !(private.enable && full.enable && private.network == full.network);
          message = "services.tender-stack.profiles.privateNode and fullLsp are both on one network, where there is one node: enable one, or set different networks.";
        }
        {
          assertion = !(routing.enable && full.enable && routing.network == full.network);
          message = "services.tender-stack.profiles.routingNode and fullLsp are both on one network, where there is one node: enable one, or set different networks.";
        }
        {
          assertion = !(wallet.enable && full.enable) || wallet.network == full.network;
          message = "services.tender-stack.profiles.walletBackend.network and fullLsp.network differ: fullLsp runs the wallet backend on its own network, so set both to one or leave walletBackend.network unset.";
        }
        {
          assertion = !(wallet.enable && wallet.rgs.enable) || wallet.network != "testnet4";
          message = "services.tender-stack.profiles.walletBackend.rgs.enable is on for testnet4, which services.tender-stack.rgs does not serve: turn it off.";
        }
        {
          assertion =
            !(
              wallet.enable
              && (wallet.network == "regtest" || wallet.network == "signet")
              && (rgsOf wallet.network).enable
            )
            || wallet.rgs.peers != null
            || options.services.tender-stack.rgs.${wallet.network}.peers.isDefined;
          message = "services.tender-stack.profiles.walletBackend runs RGS on a network without public peers: set services.tender-stack.profiles.walletBackend.rgs.peers (fullLsp.rgs.peers under fullLsp).";
        }
      ];
    }
  ];
}
