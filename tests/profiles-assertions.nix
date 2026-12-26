# Spec 09: what the profiles set, what yields to the host and what they refuse, evaluated without a VM.
{
  pkgs,
  module,
  profiles,
}:
let
  inherit (pkgs) lib;

  evalModule =
    imported: settings:
    (pkgs.nixos [
      imported
      settings
      {
        system.stateVersion = lib.trivial.release;
        boot.loader.grub.enable = false;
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
        services.lsp.profiles.walletBackend = {
          enable = true;
          inherit network;
        };
      } extra
    );

  full =
    network: extra:
    eval (
      lib.recursiveUpdate {
        services.lsp.profiles.fullLsp = {
          enable = true;
          inherit network;
          lsps2 = terms;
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
          lib.attrNames (lib.filterAttrs (_: v: v.enable) c.services.lsp.${service})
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
        services.lsp.profiles.hardenedHost.enable = true;
        systemd.coredump.enable = false;
      } extra
    );

  rgsRefusal = "services.lsp.profiles.walletBackend runs RGS on a network without public peers: set services.lsp.profiles.walletBackend.rgs.peers (fullLsp.rgs.peers under fullLsp).";
  testnet4Refusal = "services.lsp.profiles.walletBackend.rgs.enable is on for testnet4, which services.lsp.rgs does not serve: turn it off.";
  mismatchRefusal = "services.lsp.profiles.walletBackend.network and fullLsp.network differ: fullLsp runs the wallet backend on its own network, so set both to one or leave walletBackend.network unset.";

  wrong = lib.runTests {
    testDefaultWithProfilesOff = {
      expr =
        let
          c = eval { };
        in
        {
          enabled = enabled c;
          failing = failing c;
          dbus = c.services.lsp.security.dbusHideProcessInformation;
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
            services.lsp.profiles = {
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
          firewall = c.networking.firewall.enable;
          dbus = c.services.lsp.security.dbusHideProcessInformation;
          enabled = enabled c;
        };
      expected = {
        sysctls = hardenedSysctls;
        firewall = true;
        dbus = true;
        enabled = [ ];
      };
    };

    testHardenedHostYields = {
      expr =
        let
          c = hardened {
            boot.kernel.sysctl."kernel.kptr_restrict" = 1;
            networking.firewall.enable = false;
            services.lsp.security.dbusHideProcessInformation = false;
          };
        in
        {
          sysctls = lspSysctls c;
          firewall = c.networking.firewall.enable;
          dbus = c.services.lsp.security.dbusHideProcessInformation;
        };
      expected = {
        sysctls = hardenedSysctls // {
          "kernel.kptr_restrict" = 1;
        };
        firewall = false;
        dbus = false;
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
              c = wallet network { };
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
              node = c.services.lsp.ldk-server.${network};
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

    testNothingBeyondLoopback = {
      expr =
        let
          c = full "mutinynet" { services.lsp.profiles.walletBackend.fulcrum.enable = true; };
          lsp = c.services.lsp;
        in
        {
          binds = lib.unique (
            map (s: lsp.${s}.mutinynet.bindAddress) [
              "esplora"
              "fulcrum"
              "ldk-server"
              "rgs"
              "vss-server"
            ]
          );
          fulcrum = lsp.fulcrum.mutinynet.enable;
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
          c = full "regtest" { services.lsp.ldk-server.regtest.lsps2.enable = false; };
        in
        failing c;
      expected = [ ];
    };

    testBackupDir = {
      expr =
        let
          c = full "mutinynet" { services.lsp.profiles.fullLsp.backupDir = "/mnt/backup"; };
        in
        {
          vss = c.services.lsp.vss-server.mutinynet.backup.directory;
          rgs = c.services.lsp.rgs.mutinynet.backup.directory;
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
            services.lsp = {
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
          inherit (c.services.lsp.vss-server.regtest) backup;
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
            services.lsp = {
              profiles.fullLsp.backupDir = "/mnt/backup";
              rgs.mutinynet.enable = false;
            };
          };
        in
        {
          backup = c.services.lsp.rgs.mutinynet.backup.enable;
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
            services.lsp = {
              vss-server.mutinynet.port = 9000;
              rgs.mutinynet = {
                bindAddress = "0.0.0.0";
                firewall.managed = false;
              };
            };
          };
        in
        {
          port = c.services.lsp.vss-server.mutinynet.port;
          bind = c.services.lsp.rgs.mutinynet.bindAddress;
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
          c = full "mutinynet" { services.lsp.ldk-server.mutinynet.rgsServerUrl = url; };
        in
        {
          url = c.services.lsp.ldk-server.mutinynet.rgsServerUrl;
          failing = failing c;
        };
      expected = {
        url = "http://127.0.0.1:38011/snapshot/v2";
        failing = [ ];
      };
    };

    testRefusals = {
      expr = {
        testnet4 = failing (wallet "testnet4" { services.lsp.profiles.walletBackend.rgs.enable = true; });
        testnet4Full = failing (full "testnet4" { services.lsp.profiles.fullLsp.rgs.enable = true; });
        regtest = failing (wallet "regtest" { services.lsp.profiles.walletBackend.rgs.enable = true; });
        signet = failing (wallet "signet" { services.lsp.profiles.walletBackend.rgs.enable = true; });
        direct = failing (wallet "regtest" { services.lsp.rgs.regtest.enable = true; });
        mismatch = failing (full "regtest" { services.lsp.profiles.walletBackend.network = "mutinynet"; });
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
            services.lsp.profiles.walletBackend.rgs = {
              enable = true;
              peers = [ peer ];
            };
          }
        );
        service = failing (
          wallet "signet" {
            services.lsp.profiles.walletBackend.rgs.enable = true;
            services.lsp.rgs.signet.peers = [ peer ];
          }
        );
        off = failing (
          wallet "regtest" {
            services.lsp.profiles.walletBackend.rgs.enable = true;
            services.lsp.rgs.regtest.enable = false;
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
                services.lsp.profiles.fullLsp = {
                  enable = true;
                  network = "regtest";
                  inherit lsps2;
                };
              }).services.lsp.ldk-server.regtest.lsps2.openingFeePpm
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
  };
in
pkgs.runCommand "profiles-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
