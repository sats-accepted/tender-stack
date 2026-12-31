# Spec: specs/architecture.md: RGS, the module's assertions, regtest's missing peers and its package's place in the unit, evaluated without a VM.
{
  pkgs,
  module,
  # For backup repositories that clash across modules.
  vss,
}:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  nixos =
    settings:
    evalNixos [
      module
      { system.stateVersion = lib.trivial.release; }
      settings
    ];

  evaluate = settings: (nixos settings).config;

  # The option named first by each services.tender-stack.rgs assertion that fails, mutinynet enabled.
  failing =
    settings:
    let
      config = evaluate {
        imports = [ settings ];
        services.tender-stack.rgs.mutinynet.enable = true;
      };
    in
    # Conditions first: other modules' messages may not evaluate while their assertions hold.
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message
      ) config.assertions
    );

  # Named unlike its binary: getExe would fall back to bin/rgs-stand-in.
  stand-in =
    pkgs.runCommand "rgs-stand-in" { }
      "mkdir -p $out/bin && touch $out/bin/rapid-gossip-sync-server";

  wrong = lib.runTests {
    testExecStart = {
      expr =
        (evaluate {
          services.tender-stack.rgs.mutinynet = {
            enable = true;
            package = stand-in;
          };
        }).systemd.services.rgs-mutinynet.serviceConfig.ExecStart;
      expected = "${stand-in}/bin/rapid-gossip-sync-server";
    };
    testLoopbackWithoutFirewall = {
      expr = failing {
        services.tender-stack.rgs.mutinynet.bindAddress = "127.0.0.2";
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testBeyondLoopbackWithFirewall = {
      expr = failing { services.tender-stack.rgs.mutinynet.bindAddress = "0.0.0.0"; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.tender-stack.rgs.mutinynet.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.tender-stack.rgs.mutinynet.bindAddress" ];
    };
    testBeyondLoopbackWithFirewalldAlone = {
      expr = failing {
        services.tender-stack.rgs.mutinynet.bindAddress = "0.0.0.0";
        networking.firewall.enable = false;
        services.firewalld.enable = true;
      };
      expected = [ "services.tender-stack.rgs.mutinynet.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.tender-stack.rgs.mutinynet.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.tender-stack.rgs.mutinynet.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.tender-stack.rgs.mutinynet = {
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ ];
    };
    testUnmanagedFirewall = {
      expr = failing {
        services.tender-stack.rgs.mutinynet = {
          bindAddress = "::";
          firewall.managed = false;
        };
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testEachNetworkItsOwn = {
      expr = failing {
        services.tender-stack.rgs.regtest = {
          enable = true;
          peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ "services.tender-stack.rgs.regtest.firewall.interfaces" ];
    };
    testBackupInState = {
      expr = failing {
        services.tender-stack.rgs.mutinynet.backup = {
          enable = true;
          directory = "/var/lib/rgs-mutinynet-postgresql/backup";
        };
      };
      expected = [ "services.tender-stack.rgs.mutinynet.backup.directory" ];
    };
    # Mainnet's backup is checked beside mutinynet's.
    testBackupInStateMainnet = {
      expr = failing {
        services.tender-stack.rgs.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/tmp/rgs-mainnet";
          };
        };
        services.tender-stack.rgs.mutinynet.backup = {
          enable = true;
          directory = "/mnt/backup/rgs-mutinynet";
        };
      };
      expected = [ "services.tender-stack.rgs.mainnet.backup.directory" ];
    };
    testBackupsShareDirectory = {
      expr = failing {
        services.tender-stack.rgs.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/mnt/backup/rgs";
          };
        };
        services.tender-stack.rgs.mutinynet.backup = {
          enable = true;
          directory = "/mnt/backup/rgs/mutinynet";
        };
      };
      expected = [
        "services.tender-stack.rgs.mainnet.backup.directory"
        "services.tender-stack.rgs.mutinynet.backup.directory"
      ];
    };
    # RGS's state is 0750 to rgs-mutinynet: mainnet's cluster could not reach a repository in it.
    testBackupInOtherState = {
      expr = failing {
        services.tender-stack.rgs.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/var/lib/rgs-mutinynet/backup";
          };
        };
      };
      expected = [ "services.tender-stack.rgs.mainnet.backup.directory" ];
    };
    # Both modules load nix/backups.nix once and check each other's repositories.
    testBackupShareWithVss = {
      expr =
        let
          inherit
            (evalNixos [
              module
              vss
              { system.stateVersion = lib.trivial.release; }
              {
                services.tender-stack.vss-server.mutinynet = {
                  enable = true;
                  backup = {
                    enable = true;
                    directory = "/mnt/backup";
                  };
                };
                services.tender-stack.rgs.mutinynet = {
                  enable = true;
                  backup = {
                    enable = true;
                    directory = "/mnt/backup/rgs";
                  };
                };
              }
            ])
            config
            ;
        in
        map (a: lib.head (lib.splitString " " a.message)) (
          lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack." a.message) config.assertions
        );
      expected = [
        "services.tender-stack.rgs.mutinynet.backup.directory"
        "services.tender-stack.vss-server.mutinynet.backup.directory"
      ];
    };
    # RGS's database is hyphenated, unlike VSS's.
    testPsqlWrapper = {
      expr =
        let
          config = evaluate { services.tender-stack.rgs.mutinynet.enable = true; };
        in
        map (p: lib.hasInfix "--dbname=rgs-mutinynet " p.text) (
          lib.filter (p: lib.getName p == "psql-rgs-mutinynet") config.environment.systemPackages
        );
      expected = [ true ];
    };
    # Each network's cluster takes its own setting: mutinynet's on, mainnet's off.
    testBackupPerNetwork = {
      expr =
        let
          config = evaluate {
            services.tender-stack.rgs = {
              mainnet.enable = true;
              mutinynet = {
                enable = true;
                backup = {
                  enable = true;
                  directory = "/mnt/backup/rgs-mutinynet";
                };
              };
            };
          };
          archives =
            unit: lib.hasInfix "archive_mode=on" config.systemd.services.${unit}.serviceConfig.ExecStart;
        in
        {
          mutinynet = archives "rgs-mutinynet-postgresql";
          mainnet = archives "rgs-mainnet-postgresql";
          timers = lib.filter (lib.hasPrefix "rgs-") (lib.attrNames config.systemd.timers);
        };
      expected = {
        mutinynet = true;
        mainnet = false;
        timers = [
          "rgs-mainnet-freshness-check"
          "rgs-mutinynet-freshness-check"
          "rgs-mutinynet-postgresql-backup"
          "rgs-mutinynet-postgresql-backup-check"
        ];
      };
    };
    testFreshnessMaxAgeAtInterval = {
      expr =
        let
          config = evaluate {
            services.tender-stack.rgs.mutinynet = {
              enable = true;
              freshnessCheck.maxAge = 10800;
            };
          };
        in
        map (a: a.message) (
          lib.filter (
            a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message
          ) config.assertions
        );
      expected = [
        "services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge (10800) must exceed RGS's 10,800 s snapshot interval; set it above 10800."
      ];
    };
    testFreshnessMaxAgeAboveInterval = {
      expr = failing { services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge = 10801; };
      expected = [ ];
    };
    testRegtestNeedsPeers = {
      expr =
        let
          inherit
            ((nixos { services.tender-stack.rgs.regtest.enable = true; }).options.services.tender-stack.rgs)
            regtest
            signet
            mainnet
            ;
        in
        {
          regtest = regtest.peers.isDefined;
          signet = signet.peers.isDefined;
          mainnet = mainnet.peers.isDefined;
        };
      expected = {
        regtest = false;
        signet = false;
        mainnet = true;
      };
    };
    testNoTestnet4 = {
      expr = (nixos { }).options.services.tender-stack.rgs ? testnet4;
      expected = false;
    };
    testSignetDefaults = {
      expr =
        let
          cfg = evaluate {
            services.tender-stack.rgs.signet = {
              enable = true;
              peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
            };
          };
        in
        {
          port = cfg.services.tender-stack.rgs.signet.port;
          network = cfg.systemd.services.rgs-signet.environment.RAPID_GOSSIP_SYNC_SERVER_NETWORK;
          restPort = cfg.systemd.services.rgs-signet.environment.BITCOIN_REST_PORT;
        };
      expected = {
        port = 58011;
        network = "signet";
        restPort = "58332";
      };
    };
    testPrunedBitcoindFails = {
      expr = failing { services.tender-stack.bitcoind.mutinynet.prune = 550; };
      expected = [ "services.tender-stack.rgs.mutinynet" ];
    };
    testHttpEnabledByDefault = {
      expr =
        (evaluate { services.tender-stack.rgs.mutinynet.enable = true; }).systemd.services
          ? rgs-mutinynet-http;
      expected = true;
    };
    testHttpDisabledOmitsService = {
      expr =
        let
          cfg = evaluate {
            services.tender-stack.rgs.mutinynet = {
              enable = true;
              http.enable = false;
              bindAddress = "192.0.2.1";
            };
            networking.firewall.enable = false;
          };
        in
        {
          http = cfg.systemd.services ? rgs-mutinynet-http;
          rgs = cfg.systemd.services ? rgs-mutinynet;
          freshness = cfg.systemd.services ? rgs-mutinynet-freshness-check;
          assertions = map (a: a.message) (
            lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message) cfg.assertions
          );
        };
      expected = {
        http = false;
        rgs = true;
        freshness = true;
        assertions = [ ];
      };
    };
    testHttpDisabledWithInterfacesFails = {
      expr =
        let
          cfg = evaluate {
            services.tender-stack.rgs.mutinynet = {
              enable = true;
              http.enable = false;
              bindAddress = "0.0.0.0";
              firewall.interfaces = [ "eth1" ];
            };
          };
        in
        map (a: a.message) (
          lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message) cfg.assertions
        );
      expected = [
        "services.tender-stack.rgs.mutinynet.firewall.interfaces names interfaces, but http.enable is off: enable http.enable or clear firewall.interfaces."
      ];
    };
    testRemoteBitcoindIpv4 = {
      expr =
        let
          settings = {
            services.tender-stack.bitcoind.mutinynet.prune = 550;
            services.tender-stack.rgs.mutinynet.bitcoind.remote = {
              address = "192.0.2.10";
              port = 38332;
            };
          };
          cfg = evaluate {
            imports = [
              { services.tender-stack.rgs.mutinynet.enable = true; }
              settings
            ];
          };
          svc = cfg.systemd.services.rgs-mutinynet;
        in
        {
          failing = failing settings;
          localBitcoindEnabled = cfg.services.tender-stack.bitcoind.mutinynet.enable;
          inherit (svc) wants after;
          domain = svc.environment.BITCOIN_REST_DOMAIN;
          port = svc.environment.BITCOIN_REST_PORT;
          hasUser =
            (nixos { })
            .options.services.tender-stack.rgs.mutinynet.bitcoind.remote.type.nestedTypes.elemType.getSubOptions
              [ ]
              ? user;
        };
      expected = {
        failing = [ ];
        localBitcoindEnabled = false;
        wants = [ "rgs-mutinynet-postgresql.service" ];
        after = [ "rgs-mutinynet-postgresql.service" ];
        domain = "192.0.2.10";
        port = "38332";
        hasUser = false;
      };
    };
    testRemoteBitcoindIpv6Fails = {
      expr = failing {
        services.tender-stack.rgs.mutinynet.bitcoind.remote = {
          address = "fd00::1";
          port = 38332;
        };
      };
      expected = [ "services.tender-stack.rgs.mutinynet.bitcoind.remote.address" ];
    };
    testRemoteBitcoindTypes = {
      expr =
        let
          admits =
            overrides:
            (builtins.tryEval (
              let
                x =
                  (evaluate {
                    services.tender-stack.rgs.mutinynet = {
                      enable = true;
                      bitcoind.remote = {
                        address = "192.0.2.10";
                        port = 38332;
                      }
                      // overrides;
                    };
                  }).services.tender-stack.rgs.mutinynet.bitcoind.remote;
              in
              builtins.deepSeq x x
            )).success;
        in
        map admits [
          { }
          { port = 0; }
          { address = "fe80::1"; }
          { address = "::ffff:127.0.0.1"; }
          { address = "0.0.0.0"; }
          { address = "::"; }
        ];
      expected = [
        true
        false
        false
        false
        false
        false
      ];
    };
    testBackupAssertionsWired = {
      expr =
        let
          s3 = {
            enable = true;
            type = "s3";
            encryption = {
              enable = true;
              passphraseFile = "/run/secrets/rgs-pass";
            };
            s3 = {
              bucket = "rgs-backups";
              endpoint = "s3.example.test";
              region = "us-east-1";
              keyFile = "/run/secrets/rgs-key";
              secretKeyFile = "/run/secrets/rgs-secret";
            };
          };
          s3Cfg = evaluate {
            services.tender-stack.rgs.mutinynet = {
              enable = true;
              backup = s3;
            };
          };
          pgSc = s3Cfg.systemd.services.rgs-mutinynet-postgresql.serviceConfig;
        in
        {
          posixMissingDir = failing { services.tender-stack.rgs.mutinynet.backup.enable = true; };
          s3WithoutEnc = failing {
            services.tender-stack.rgs.mutinynet.backup = s3 // {
              encryption = {
                enable = false;
                passphraseFile = null;
              };
            };
          };
          validS3 = failing { services.tender-stack.rgs.mutinynet.backup = s3; };
          s3DropsPrivateNetwork = pgSc ? PrivateNetwork;
          s3DropsIpDeny = pgSc ? IPAddressDeny;
          s3Inaccessible = pgSc.InaccessiblePaths;
          s3PgNoListen = lib.hasInfix "-c listen_addresses=" pgSc.ExecStart;
        };
      expected = {
        posixMissingDir = [ "services.tender-stack.rgs.mutinynet.backup.directory" ];
        s3WithoutEnc = [ "services.tender-stack.rgs.mutinynet.backup.encryption.enable" ];
        validS3 = [ ];
        s3DropsPrivateNetwork = false;
        s3DropsIpDeny = false;
        s3Inaccessible = [ "-/run/dbus" ];
        s3PgNoListen = true;
      };
    };
  };
  ipv6Conf = lib.last (
    lib.splitString " "
      (evaluate {
        services.tender-stack.rgs.mutinynet = {
          enable = true;
          bindAddress = "::1";
        };
      }).systemd.services.rgs-mutinynet-http.serviceConfig.ExecStart
  );
  signetConf = lib.last (
    lib.splitString " "
      (evaluate {
        services.tender-stack.rgs.signet = {
          enable = true;
          peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
        };
      }).systemd.services.rgs-signet-http.serviceConfig.ExecStart
  );
in
pkgs.runCommand "rgs-assertions" { } (
  if wrong == [ ] then
    ''
      grep -qF 'listen [::1]:38011;' ${ipv6Conf}
      grep -qF 'listen 127.0.0.1:58011;' ${signetConf}
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
