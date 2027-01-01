# Spec: specs/architecture.md: what the profiles set, what yields to the host and what they refuse, evaluated without a VM.
{
  pkgs,
  module,
  profiles,
}:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  evalModule =
    imported: settings:
    (evalNixos [
      imported
      settings
      {
        system.stateVersion = lib.trivial.release;
        fileSystems."/" = {
          device = "nodev";
          fsType = "tmpfs";
        };
      }
    ]).config;
  eval = evalModule module;

  failing = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);

  peer = "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735";

  terms = {
    openingFeePpm = 10000;
    minOpeningFeeMsat = 0;
    minPaymentSizeMsat = 1010102;
    maxPaymentSizeMsat = 250000000;
    overProvisioningPpm = 1000000;
  };

  wallet =
    network: extra:
    eval (
      lib.recursiveUpdate {
        services.tender-stack.profiles.walletBackend = {
          enable = true;
          inherit network;
        };
      } extra
    );

  full =
    network: extra:
    eval (
      lib.recursiveUpdate {
        services.tender-stack.profiles.fullLsp = {
          enable = true;
          inherit network;
          lsps2 = terms;
        };
      } extra
    );

  private =
    network: extra:
    eval (
      lib.recursiveUpdate {
        services.tender-stack.profiles.privateNode = {
          enable = true;
          inherit network;
        };
      } extra
    );

  routing =
    network: extra:
    eval (
      lib.recursiveUpdate {
        services.tender-stack.profiles.routingNode = {
          enable = true;
          inherit network;
          alias = "routing";
        };
      } extra
    );

  # Every service instance a configuration enables, as "<service>.<network>".
  enabled =
    c:
    lib.concatMap
      (
        service:
        map (net: "${service}.${net}") (
          lib.attrNames (lib.filterAttrs (_: v: v.enable) c.services.tender-stack.${service})
        )
      )
      [
        "bitcoind"
        "esplora"
        "fulcrum"
        "ldk-server"
        "rgs"
        "vss-server"
      ];

  walletUnits =
    network:
    map (service: "${service}.${network}") [
      "bitcoind"
      "esplora"
    ];
  expectedWallet =
    network: rgs:
    walletUnits network ++ lib.optional rgs "rgs.${network}" ++ [ "vss-server.${network}" ];
  expectedFull =
    network: rgs:
    walletUnits network
    ++ [ "ldk-server.${network}" ]
    ++ lib.optional rgs "rgs.${network}"
    ++ [ "vss-server.${network}" ];

  nodeNetworks = [
    "mutinynet"
    "testnet4"
    "signet"
    "regtest"
  ];
  nodeFacts =
    network: c:
    let
      node = c.services.tender-stack.ldk-server.${network};
      bitcoind = c.services.tender-stack.bitcoind.${network};
    in
    {
      enabled = enabled c;
      failing = failing c;
      lsps2 = node.lsps2.enable;
      rgs = node.rgsServerUrl;
      inherit (node) alias announcementAddresses;
      upstream =
        node.package.drvPath == c.services.tender-stack.internal.packages.ldk-server-upstream.drvPath;
      status = c.services.tender-stack.status.enable;
      bind = node.bindAddress;
      p2pListen = bitcoind.p2p.listen;
      rpcBind = bitcoind.rpc.bind;
      tcp = c.networking.firewall.allowedTCPPorts;
      interfaces = lib.concatMap (i: i.allowedTCPPorts) (lib.attrValues c.networking.firewall.interfaces);
    };
  expectedNode = network: alias: announcementAddresses: {
    enabled = [
      "bitcoind.${network}"
      "ldk-server.${network}"
    ];
    failing = [ ];
    lsps2 = false;
    rgs = null;
    inherit alias announcementAddresses;
    upstream = true;
    status = true;
    bind = "127.0.0.1";
    p2pListen = false;
    rpcBind = [ ];
    tcp = [ ];
    interfaces = [ ];
  };

  lspSysctls = c: {
    inherit (c.boot.kernel.sysctl)
      "net.mptcp.enabled"
      "kernel.yama.ptrace_scope"
      "fs.protected_fifos"
      "fs.protected_regular"
      "fs.suid_dumpable"
      "kernel.core_pattern"
      "net.ipv4.tcp_rfc1337"
      "dev.tty.ldisc_autoload"
      "kernel.kptr_restrict"
      "kernel.dmesg_restrict"
      ;
  };
  hardenedSysctls = {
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

  hardened =
    extra:
    eval (
      lib.recursiveUpdate {
        services.tender-stack.profiles.hardenedHost.enable = true;
        systemd.coredump.enable = false;
      } extra
    );

  rgsRefusal = "services.tender-stack.profiles.walletBackend runs RGS on a network without public peers: set services.tender-stack.profiles.walletBackend.rgs.peers (fullLsp.rgs.peers under fullLsp).";
  testnet4Refusal = "services.tender-stack.profiles.walletBackend.rgs.enable is on for testnet4, which services.tender-stack.rgs does not serve: turn it off.";
  oneNodeRefusal =
    a: b:
    "services.tender-stack.profiles.${a} and ${b} are both on one network, where there is one node: enable one, or set different networks.";
  mismatchRefusal = "services.tender-stack.profiles.walletBackend.network and fullLsp.network differ: fullLsp runs the wallet backend on its own network, so set both to one or leave walletBackend.network unset.";

  wrong = lib.runTests {
    testDefaultWithProfilesOff = {
      expr =
        let
          c = eval { };
        in
        {
          enabled = enabled c;
          failing = failing c;
          dbus = c.services.tender-stack.security.dbusHideProcessInformation;
          kptr = c.boot.kernel.sysctl."kernel.kptr_restrict";
        };
      expected = {
        enabled = [ ];
        failing = [ ];
        dbus = false;
        kptr = 1;
      };
    };

    testProfilesStandsAlone = {
      expr =
        let
          c = evalModule profiles {
            services.tender-stack.profiles = {
              hardenedHost.enable = true;
              fullLsp = {
                enable = true;
                network = "mutinynet";
                lsps2 = terms;
              };
            };
          };
        in
        {
          enabled = enabled c;
          failing = failing c;
        };
      expected = {
        enabled = expectedFull "mutinynet" true;
        failing = [ ];
      };
    };

    testHardenedHost = {
      expr =
        let
          c = hardened { };
        in
        {
          sysctls = lspSysctls c;
          dbus = c.services.tender-stack.security.dbusHideProcessInformation;
          enabled = enabled c;
        };
      expected = {
        sysctls = hardenedSysctls;
        dbus = true;
        enabled = [ ];
      };
    };

    testHardenedHostYields = {
      expr =
        let
          c = hardened {
            boot.kernel.sysctl."kernel.kptr_restrict" = 1;
            services.tender-stack.security.dbusHideProcessInformation = false;
          };
        in
        {
          sysctls = lspSysctls c;
          dbus = c.services.tender-stack.security.dbusHideProcessInformation;
        };
      expected = {
        sysctls = hardenedSysctls // {
          "kernel.kptr_restrict" = 1;
        };
        dbus = false;
      };
    };

    testServiceProfilesEnableFirewall = {
      expr =
        let
          # Between mkDefault (1000) and nixpkgs' mkOptionDefault (1500), so only a profile setting mkDefault true flips it back on.
          baseOff = {
            networking.firewall.enable = lib.mkOverride 1200 false;
          };
        in
        {
          hardenedOnly = (hardened baseOff).networking.firewall.enable;
          private = (private "regtest" baseOff).networking.firewall.enable;
          routing = (routing "regtest" baseOff).networking.firewall.enable;
          wallet = (wallet "regtest" baseOff).networking.firewall.enable;
          full = (full "regtest" baseOff).networking.firewall.enable;
          yields = (full "regtest" { networking.firewall.enable = false; }).networking.firewall.enable;
        };
      expected = {
        hardenedOnly = false;
        private = true;
        routing = true;
        wallet = true;
        full = true;
        yields = false;
      };
    };

    testWalletBackendNetworks = {
      expr =
        lib.genAttrs
          [
            "mainnet"
            "mutinynet"
            "testnet4"
            "signet"
            "regtest"
          ]
          (
            network:
            let
              c = wallet network (
                lib.optionalAttrs (network == "mainnet") {
                  services.tender-stack.profiles.walletBackend.backupDir = "/mnt/backup";
                }
              );
            in
            {
              enabled = enabled c;
              failing = failing c;
            }
          );
      expected =
        lib.mapAttrs
          (network: rgs: {
            enabled = expectedWallet network rgs;
            failing = [ ];
          })
          {
            mainnet = true;
            mutinynet = true;
            testnet4 = false;
            signet = false;
            regtest = false;
          };
    };

    testMainnetWalletBackendRequiresBackup = {
      expr = {
        noBackup = map (m: lib.head (lib.splitString " " m)) (failing (wallet "mainnet" { }));
        withBackupDir = failing (
          wallet "mainnet" { services.tender-stack.profiles.walletBackend.backupDir = "/mnt/backup"; }
        );
        withAck = failing (
          wallet "mainnet" { services.tender-stack.vss-server.mainnet.acknowledgeNoBackup = true; }
        );
      };
      expected = {
        noBackup = [ "services.tender-stack.vss-server.mainnet.backup.enable" ];
        withBackupDir = [ ];
        withAck = [ ];
      };
    };

    testFullLspAnnouncementAddresses = {
      expr =
        let
          c = full "mutinynet" {
            services.tender-stack.profiles.fullLsp = {
              alias = "public-lsp";
              announcementAddresses = [ "203.0.113.10:39735" ];
            };
          };
        in
        {
          failing = failing c;
          inherit (c.services.tender-stack.ldk-server.mutinynet) alias announcementAddresses;
        };
      expected = {
        failing = [ ];
        alias = "public-lsp";
        announcementAddresses = [ "203.0.113.10:39735" ];
      };
    };

    testFullLspNetworks = {
      expr =
        lib.genAttrs
          [
            "mutinynet"
            "testnet4"
            "signet"
            "regtest"
          ]
          (
            network:
            let
              c = full network { };
              node = c.services.tender-stack.ldk-server.${network};
            in
            {
              enabled = enabled c;
              failing = failing c;
              lsps2 = node.lsps2.enable;
              rgs = node.rgsServerUrl;
            }
          );
      expected =
        lib.mapAttrs
          (network: rgs: {
            enabled = expectedFull network rgs;
            failing = [ ];
            lsps2 = true;
            rgs = null;
          })
          {
            mutinynet = true;
            testnet4 = false;
            signet = false;
            regtest = false;
          };
    };

    testPrivateNodeNetworks = {
      expr = lib.genAttrs nodeNetworks (network: nodeFacts network (private network { }));
      expected = lib.genAttrs nodeNetworks (network: expectedNode network null [ ]);
    };

    testRoutingNodeNetworks = {
      expr = lib.genAttrs nodeNetworks (
        network:
        nodeFacts network (
          routing network {
            services.tender-stack.profiles.routingNode.announcementAddresses = [ "203.0.113.10:9735" ];
          }
        )
      );
      expected = lib.genAttrs nodeNetworks (
        network: expectedNode network "routing" [ "203.0.113.10:9735" ]
      );
    };

    testRoutingNodeAliasRequired = {
      expr =
        (builtins.tryEval
          (eval {
            services.tender-stack.profiles.routingNode = {
              enable = true;
              network = "regtest";
            };
          }).services.tender-stack.ldk-server.regtest.alias
        ).success;
      expected = false;
    };

    testOneNodePerNetwork = {
      expr = {
        privateRouting = failing (
          private "regtest" {
            services.tender-stack.profiles.routingNode = {
              enable = true;
              network = "regtest";
              alias = "routing";
            };
          }
        );
        privateFull = failing (
          full "regtest" {
            services.tender-stack.profiles.privateNode = {
              enable = true;
              network = "regtest";
            };
          }
        );
        routingFull = failing (
          full "regtest" {
            services.tender-stack.profiles = {
              fullLsp.alias = "full";
              routingNode = {
                enable = true;
                network = "regtest";
                alias = "routing";
              };
            };
          }
        );
      };
      expected = {
        privateRouting = [ (oneNodeRefusal "privateNode" "routingNode") ];
        privateFull = [ (oneNodeRefusal "privateNode" "fullLsp") ];
        routingFull = [ (oneNodeRefusal "routingNode" "fullLsp") ];
      };
    };

    testNodesOnSeparateNetworks = {
      expr =
        let
          c = private "regtest" {
            services.tender-stack.profiles.routingNode = {
              enable = true;
              network = "mutinynet";
              alias = "routing";
            };
          };
        in
        {
          enabled = enabled c;
          failing = failing c;
        };
      expected = {
        enabled = [
          "bitcoind.mutinynet"
          "bitcoind.regtest"
          "ldk-server.mutinynet"
          "ldk-server.regtest"
        ];
        failing = [ ];
      };
    };

    testPrivateNodeBesideWalletBackend = {
      expr =
        let
          c = private "regtest" {
            services.tender-stack.profiles.walletBackend = {
              enable = true;
              network = "regtest";
            };
          };
        in
        {
          enabled = enabled c;
          failing = failing c;
        };
      expected = {
        enabled = expectedFull "regtest" false;
        failing = [ ];
      };
    };

    testNothingBeyondLoopback = {
      expr =
        let
          c = full "mutinynet" { services.tender-stack.profiles.walletBackend.fulcrum.enable = true; };
          stack = c.services.tender-stack;
        in
        {
          binds = lib.unique (
            map (s: stack.${s}.mutinynet.bindAddress) [
              "esplora"
              "fulcrum"
              "ldk-server"
              "rgs"
              "vss-server"
            ]
          );
          fulcrum = stack.fulcrum.mutinynet.enable;
          tcp = c.networking.firewall.allowedTCPPorts;
          interfaces = lib.concatMap (i: i.allowedTCPPorts) (lib.attrValues c.networking.firewall.interfaces);
        };
      expected = {
        binds = [ "127.0.0.1" ];
        fulcrum = true;
        tcp = [ ];
        interfaces = [ ];
      };
    };

    testLspsOffLeavesNoTerms = {
      expr =
        let
          c = full "regtest" { services.tender-stack.ldk-server.regtest.lsps2.enable = false; };
        in
        failing c;
      expected = [ ];
    };

    testBackupDir = {
      expr =
        let
          c = full "mutinynet" { services.tender-stack.profiles.fullLsp.backupDir = "/mnt/backup"; };
        in
        {
          vss = c.services.tender-stack.vss-server.mutinynet.backup.directory;
          rgs = c.services.tender-stack.rgs.mutinynet.backup.directory;
          failing = failing c;
        };
      expected = {
        vss = "/mnt/backup/vss-mutinynet-postgresql";
        rgs = "/mnt/backup/rgs-mutinynet-postgresql";
        failing = [ ];
      };
    };

    testS3KeepsItsRepository = {
      expr =
        let
          c = full "regtest" {
            services.tender-stack = {
              profiles.fullLsp.backupDir = "/mnt/backup";
              vss-server.regtest.backup = {
                type = "s3";
                encryption = {
                  enable = true;
                  passphraseFile = "/run/secrets/pass";
                };
                s3 = {
                  bucket = "vss-backups";
                  endpoint = "s3.example.test";
                  region = "us-east-1";
                  keyFile = "/run/secrets/key";
                  secretKeyFile = "/run/secrets/secret";
                };
              };
            };
          };
          inherit (c.services.tender-stack.vss-server.regtest) backup;
        in
        {
          inherit (backup) enable directory;
          failing = failing c;
        };
      expected = {
        enable = true;
        directory = null;
        failing = [ ];
      };
    };

    testRgsOffDropsBackup = {
      expr =
        let
          c = full "mutinynet" {
            services.tender-stack = {
              profiles.fullLsp.backupDir = "/mnt/backup";
              rgs.mutinynet.enable = false;
            };
          };
        in
        {
          backup = c.services.tender-stack.rgs.mutinynet.backup.enable;
          failing = failing c;
        };
      expected = {
        backup = false;
        failing = [ ];
      };
    };

    testServiceOptionsYield = {
      expr =
        let
          c = full "mutinynet" {
            services.tender-stack = {
              vss-server.mutinynet.port = 9000;
              rgs.mutinynet = {
                bindAddress = "0.0.0.0";
                firewall.managed = false;
              };
            };
          };
        in
        {
          port = c.services.tender-stack.vss-server.mutinynet.port;
          bind = c.services.tender-stack.rgs.mutinynet.bindAddress;
        };
      expected = {
        port = 9000;
        bind = "0.0.0.0";
      };
    };

    testHostSetsRgsUrl = {
      expr =
        let
          url = "http://127.0.0.1:38011/snapshot/v2";
          c = full "mutinynet" { services.tender-stack.ldk-server.mutinynet.rgsServerUrl = url; };
        in
        {
          url = c.services.tender-stack.ldk-server.mutinynet.rgsServerUrl;
          failing = failing c;
        };
      expected = {
        url = "http://127.0.0.1:38011/snapshot/v2";
        failing = [ ];
      };
    };

    testRefusals = {
      expr = {
        testnet4 = failing (
          wallet "testnet4" { services.tender-stack.profiles.walletBackend.rgs.enable = true; }
        );
        testnet4Full = failing (
          full "testnet4" { services.tender-stack.profiles.fullLsp.rgs.enable = true; }
        );
        regtest = failing (
          wallet "regtest" { services.tender-stack.profiles.walletBackend.rgs.enable = true; }
        );
        signet = failing (
          wallet "signet" { services.tender-stack.profiles.walletBackend.rgs.enable = true; }
        );
        direct = failing (wallet "regtest" { services.tender-stack.rgs.regtest.enable = true; });
        mismatch = failing (
          full "regtest" { services.tender-stack.profiles.walletBackend.network = "mutinynet"; }
        );
      };
      expected = {
        testnet4 = [ testnet4Refusal ];
        testnet4Full = [ testnet4Refusal ];
        regtest = [ rgsRefusal ];
        signet = [ rgsRefusal ];
        direct = [ rgsRefusal ];
        mismatch = [ mismatchRefusal ];
      };
    };

    testPeersSatisfyRgs = {
      expr = {
        profile = failing (
          wallet "regtest" {
            services.tender-stack.profiles.walletBackend.rgs = {
              enable = true;
              peers = [ peer ];
            };
          }
        );
        service = failing (
          wallet "signet" {
            services.tender-stack.profiles.walletBackend.rgs.enable = true;
            services.tender-stack.rgs.signet.peers = [ peer ];
          }
        );
        off = failing (
          wallet "regtest" {
            services.tender-stack.profiles.walletBackend.rgs.enable = true;
            services.tender-stack.rgs.regtest.enable = false;
          }
        );
      };
      expected = {
        profile = [ ];
        service = [ ];
        off = [ ];
      };
    };

    testLsps2TermsRequired = {
      expr =
        lib.mapAttrs
          (
            _: lsps2:
            (builtins.tryEval
              (eval {
                services.tender-stack.profiles.fullLsp = {
                  enable = true;
                  network = "regtest";
                  inherit lsps2;
                };
              }).services.tender-stack.ldk-server.regtest.lsps2.openingFeePpm
            ).success
          )
          {
            given = terms;
            missing = removeAttrs terms [ "openingFeePpm" ];
          };
      expected = {
        given = true;
        missing = false;
      };
    };

    testProfilesInheritRgsPruning = {
      expr =
        let
          wm = wallet "mainnet" { services.tender-stack.profiles.walletBackend.backupDir = "/mnt/backup"; };
          wmu = wallet "mutinynet" { };
          fmu = full "mutinynet" { };
          pick = p: {
            inherit (p) enable maxChannels maxNodes;
          };
        in
        {
          walletMainnet = pick wm.services.tender-stack.rgs.mainnet.pruning;
          walletMutinynet = pick wmu.services.tender-stack.rgs.mutinynet.pruning;
          fullMutinynet = pick fmu.services.tender-stack.rgs.mutinynet.pruning;
        };
      expected =
        let
          defaultOn = {
            enable = true;
            maxChannels = 26000;
            maxNodes = 6500;
          };
        in
        {
          walletMainnet = defaultOn;
          walletMutinynet = defaultOn;
          fullMutinynet = defaultOn;
        };
    };
  };
in
pkgs.runCommand "profiles-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
