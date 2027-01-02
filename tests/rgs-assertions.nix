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
  stand-in-single-endpoint = stand-in.overrideAttrs (_: {
    passthru.tender-stack.snapshotPruning = true;
  });

  wrong = lib.runTests {
    testExecStart = {
      expr =
        (evaluate {
          services.tender-stack.rgs.mutinynet = {
            enable = true;
            package = stand-in;
            enableV1 = true;
            boundSymlinksToScope = false;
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
          hourly = evaluate {
            services.tender-stack.rgs.mutinynet = {
              enable = true;
              snapshotInterval = 3600;
              freshnessCheck.maxAge = 3600;
            };
          };
        in
        {
          default = map (a: a.message) (
            lib.filter (
              a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message
            ) config.assertions
          );
          hourly = map (a: a.message) (
            lib.filter (
              a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message
            ) hourly.assertions
          );
          hourlyDefaultMaxAge =
            (evaluate {
              services.tender-stack.rgs.mutinynet = {
                enable = true;
                snapshotInterval = 3600;
              };
            }).services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge;
          defaultMaxAge =
            (evaluate {
              services.tender-stack.rgs.mutinynet.enable = true;
            }).services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge;
        };
      expected = {
        default = [
          "services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge (10800) must exceed services.tender-stack.rgs.mutinynet.snapshotInterval (10800); set freshnessCheck.maxAge above 10800."
        ];
        hourly = [
          "services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge (3600) must exceed services.tender-stack.rgs.mutinynet.snapshotInterval (3600); set freshnessCheck.maxAge above 3600."
        ];
        hourlyDefaultMaxAge = 7200;
        defaultMaxAge = 14400;
      };
    };
    testFreshnessMaxAgeAboveInterval = {
      expr = {
        default = failing { services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge = 10801; };
        hourly = failing {
          services.tender-stack.rgs.mutinynet = {
            snapshotInterval = 3600;
            freshnessCheck.maxAge = 3601;
          };
        };
      };
      expected = {
        default = [ ];
        hourly = [ ];
      };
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
    testPruningDefaultsAndEnv = {
      expr =
        let
          pk1 = "02${lib.fixedWidthString 64 "a" ""}";
          pk2 = "03${lib.fixedWidthString 64 "b" ""}";
          pruneEnv =
            cfg: unit:
            lib.filterAttrs (
              k: _: lib.hasPrefix "RAPID_GOSSIP_SYNC_SERVER_PRUNE_" k
            ) cfg.systemd.services.${unit}.environment;
          mainnetCfg = evaluate { services.tender-stack.rgs.mainnet.enable = true; };
          mutinynetCfg = evaluate { services.tender-stack.rgs.mutinynet.enable = true; };
          regtestCfg = evaluate {
            services.tender-stack.rgs.regtest = {
              enable = true;
              peers = [ "${pk1}@127.0.0.1:9735" ];
            };
          };
          signetCfg = evaluate {
            services.tender-stack.rgs.signet = {
              enable = true;
              peers = [ "${pk1}@127.0.0.1:9735" ];
            };
          };
          customCfg = evaluate {
            services.tender-stack.rgs.regtest = {
              enable = true;
              peers = [ "${pk1}@127.0.0.1:9735" ];
              pruning = {
                enable = true;
                maxChannels = 100;
                maxNodes = 50;
                minCapacitySats = 100000;
                pinnedNodes = [
                  pk1
                  pk2
                ];
                hysteresisBps = 1500;
                disableGraceSecs = 3600;
              };
            };
          };
          optOutCfg = evaluate {
            services.tender-stack.rgs.mainnet = {
              enable = true;
              pruning = {
                enable = false;
                minCapacitySats = 50000;
                pinnedNodes = [ pk1 ];
              };
            };
          };
        in
        {
          mainnetPruning = mainnetCfg.services.tender-stack.rgs.mainnet.pruning;
          mutinynetPruning = mutinynetCfg.services.tender-stack.rgs.mutinynet.pruning;
          regtestPruning = regtestCfg.services.tender-stack.rgs.regtest.pruning;
          signetPruning = signetCfg.services.tender-stack.rgs.signet.pruning;
          mainnetEnv = pruneEnv mainnetCfg "rgs-mainnet";
          mutinynetEnv = pruneEnv mutinynetCfg "rgs-mutinynet";
          regtestEnv = pruneEnv regtestCfg "rgs-regtest";
          signetEnv = pruneEnv signetCfg "rgs-signet";
          customEnv = pruneEnv customCfg "rgs-regtest";
          optOutEnv = pruneEnv optOutCfg "rgs-mainnet";
          optOutFailing = map (a: a.message) (
            lib.filter (
              a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message
            ) optOutCfg.assertions
          );
        };
      expected =
        let
          pk1 = "02${lib.fixedWidthString 64 "a" ""}";
          pk2 = "03${lib.fixedWidthString 64 "b" ""}";
          defaultOn = {
            enable = true;
            maxChannels = 26000;
            maxNodes = 6500;
            minCapacitySats = 0;
            pinnedNodes = [ ];
            hysteresisBps = 2000;
            disableGraceSecs = 86400;
            checkUtxoSpentness = false;
            utxoRecheckSecs = 21600;
            utxoExclusionDelayBlocks = 72;
            utxoMaxNewAbsentPct = 5;
          };
          defaultOff = {
            enable = false;
            maxChannels = null;
            maxNodes = null;
            minCapacitySats = 0;
            pinnedNodes = [ ];
            hysteresisBps = 2000;
            disableGraceSecs = 86400;
            checkUtxoSpentness = false;
            utxoRecheckSecs = 21600;
            utxoExclusionDelayBlocks = 72;
            utxoMaxNewAbsentPct = 5;
          };
          defaultEnv = {
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_CHANNELS = "26000";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_NODES = "6500";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_HYSTERESIS_BPS = "2000";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_DISABLE_GRACE_SECS = "86400";
          };
        in
        {
          mainnetPruning = defaultOn;
          mutinynetPruning = defaultOn;
          regtestPruning = defaultOff;
          signetPruning = defaultOff;
          mainnetEnv = defaultEnv;
          mutinynetEnv = defaultEnv;
          regtestEnv = { };
          signetEnv = { };
          customEnv = {
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_CHANNELS = "100";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_MAX_NODES = "50";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_MIN_CAPACITY_SATS = "100000";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_PINNED_NODES = "${pk1},${pk2}";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_HYSTERESIS_BPS = "1500";
            RAPID_GOSSIP_SYNC_SERVER_PRUNE_DISABLE_GRACE_SECS = "3600";
          };
          optOutEnv = { };
          optOutFailing = [ ];
        };
    };
    testPruningAssertions = {
      expr =
        let
          pk1 = "02${lib.fixedWidthString 64 "1" ""}";
          pk2 = "02${lib.fixedWidthString 64 "2" ""}";
          pk3 = "03${lib.fixedWidthString 64 "3" ""}";
          msgs =
            settings:
            let
              cfg = evaluate {
                imports = [ settings ];
                services.tender-stack.rgs.mutinynet.enable = true;
              };
            in
            map (a: a.message) (
              lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message) cfg.assertions
            );
        in
        {
          missingCapability = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              enableV1 = true;
              boundSymlinksToScope = false;
            };
          };
          missingDualEndpoints = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in-single-endpoint;
              enableV1 = true;
              boundSymlinksToScope = false;
            };
          };
          missingCapabilityPruningOff = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
              enableV1 = true;
              boundSymlinksToScope = false;
            };
          };
          noLimit = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              maxChannels = null;
              maxNodes = null;
              minCapacitySats = 0;
            };
          };
          minCapOnlyAllowed = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              maxChannels = null;
              maxNodes = null;
              minCapacitySats = 100000;
            };
          };
          pinnedExceedsMaxNodes = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              maxNodes = 2;
              pinnedNodes = [
                pk1
                pk2
                pk3
              ];
            };
          };
          pinnedDuplicateOnly = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              maxNodes = 2;
              pinnedNodes = [
                pk1
                pk1
                pk2
              ];
            };
          };
          pinnedEqualMaxNodesAllowed = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              maxNodes = 2;
              pinnedNodes = [
                pk1
                pk2
              ];
            };
          };
        };
      expected = {
        missingCapability = [
          "services.tender-stack.rgs.mutinynet.package does not support dual-endpoint snapshot pruning (requires passthru.tender-stack.snapshotPruning and passthru.tender-stack.dualEndpoints): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.mutinynet.pruning.enable = false (which retires /snapshot/v2/pruned with HTTP 404; hosts upgraded from single-endpoint pruning within 42 days must keep a pruning-capable package until drain_active is false, or follow the rollback procedure in specs/architecture.md)."
        ];
        missingDualEndpoints = [
          "services.tender-stack.rgs.mutinynet.package does not support dual-endpoint snapshot pruning (requires passthru.tender-stack.snapshotPruning and passthru.tender-stack.dualEndpoints): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.mutinynet.pruning.enable = false (which retires /snapshot/v2/pruned with HTTP 404; hosts upgraded from single-endpoint pruning within 42 days must keep a pruning-capable package until drain_active is false, or follow the rollback procedure in specs/architecture.md)."
        ];
        missingCapabilityPruningOff = [ ];
        noLimit = [
          "services.tender-stack.rgs.mutinynet.pruning.enable is true without any pruning limit: set maxChannels, maxNodes, or minCapacitySats > 0, or set services.tender-stack.rgs.mutinynet.pruning.enable = false."
        ];
        minCapOnlyAllowed = [ ];
        pinnedExceedsMaxNodes = [
          "services.tender-stack.rgs.mutinynet.pruning.pinnedNodes lists 3 distinct nodes, exceeding services.tender-stack.rgs.mutinynet.pruning.maxNodes (2): raise maxNodes or remove pinnedNodes entries."
        ];
        pinnedDuplicateOnly = [
          "services.tender-stack.rgs.mutinynet.pruning.pinnedNodes contains duplicate public keys: keep each node public key at most once."
        ];
        pinnedEqualMaxNodesAllowed = [ ];
      };
    };
    testPruningTypes = {
      expr =
        let
          admits =
            pruning:
            (builtins.tryEval (
              let
                x =
                  (evaluate {
                    services.tender-stack.rgs.mutinynet = {
                      enable = true;
                      inherit pruning;
                    };
                  }).services.tender-stack.rgs.mutinynet.pruning;
              in
              builtins.deepSeq x x
            )).success;
        in
        map admits [
          { }
          { maxChannels = 0; }
          { maxNodes = 1; }
          { maxNodes = 2147483648; }
          { hysteresisBps = 10001; }
          { pinnedNodes = [ "04${lib.fixedWidthString 64 "a" ""}" ]; }
          { pinnedNodes = [ "02${lib.fixedWidthString 63 "a" ""}" ]; }
        ];
      expected = [
        true
        false
        false
        false
        false
        false
        false
      ];
    };
    testConfigurableIntervalDefaultsEnvAndAssertions = {
      expr =
        let
          snapEnv =
            settings:
            let
              cfg = evaluate {
                imports = [ settings ];
                services.tender-stack.rgs.mutinynet.enable = true;
              };
            in
            lib.filterAttrs (
              k: _:
              builtins.elem k [
                "RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL"
                "RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL"
                "RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1"
                "RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE"
              ]
            ) cfg.systemd.services.rgs-mutinynet.environment;
          msgs =
            settings:
            let
              cfg = evaluate {
                imports = [ settings ];
                services.tender-stack.rgs.mutinynet.enable = true;
              };
            in
            map (a: a.message) (
              lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message) cfg.assertions
            );
          admitsInterval =
            snapshotInterval:
            (builtins.tryEval (
              let
                x =
                  (evaluate {
                    services.tender-stack.rgs.mutinynet = {
                      enable = true;
                      inherit snapshotInterval;
                    };
                  }).services.tender-stack.rgs.mutinynet.snapshotInterval;
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          defaultEnv = snapEnv { };
          hourlyEnv = snapEnv { services.tender-stack.rgs.mutinynet.snapshotInterval = 3600; };
          noHttpExternalEnv = snapEnv { services.tender-stack.rgs.mutinynet.http.enable = false; };
          v1OnEnv = snapEnv { services.tender-stack.rgs.mutinynet.enableV1 = true; };
          noHttpOptInBoundedEnv = snapEnv {
            services.tender-stack.rgs.mutinynet = {
              http.enable = false;
              boundSymlinksToScope = true;
            };
          };
          oldPkgEnv = snapEnv {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
              enableV1 = true;
              boundSymlinksToScope = false;
            };
          };
          oldPkgDefaultFails = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
            };
          };
          oldPkgHourlyFails = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
              snapshotInterval = 3600;
              enableV1 = true;
              boundSymlinksToScope = false;
            };
          };
          oldPkgV1OffFails = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
              enableV1 = false;
              boundSymlinksToScope = false;
            };
          };
          oldPkgBoundedFails = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
              enableV1 = true;
              boundSymlinksToScope = true;
            };
          };
          oldPkgOptOutAllowed = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in;
              pruning.enable = false;
              snapshotInterval = 10800;
              enableV1 = true;
              boundSymlinksToScope = false;
            };
          };
          timerCalendar =
            (evaluate { services.tender-stack.rgs.mutinynet.enable = true; })
            .systemd.timers.rgs-mutinynet-freshness-check.timerConfig.OnCalendar;
          intervalTypes = map admitsInterval [
            3600
            7200
            10800
            14400
            21600
            28800
            43200
            86400
            1800
            5400
            172800
          ];
        };
      expected =
        let
          capMsg = [
            "services.tender-stack.rgs.mutinynet.package does not support configurable snapshot interval, v1 suppression, or bounded symlinks (requires passthru.tender-stack.configurableInterval): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.mutinynet.snapshotInterval = 10800, enableV1 = true, and boundSymlinksToScope = false."
          ];
        in
        {
          defaultEnv = {
            RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = "10800";
            RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600";
            RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1 = "false";
            RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE = "true";
          };
          hourlyEnv = {
            RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = "3600";
            RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600";
            RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1 = "false";
            RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE = "true";
          };
          noHttpExternalEnv = {
            RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = "10800";
            RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600";
            RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1 = "false";
          };
          v1OnEnv = {
            RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = "10800";
            RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600";
            RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE = "true";
          };
          noHttpOptInBoundedEnv = {
            RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = "10800";
            RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL = "3600";
            RAPID_GOSSIP_SYNC_SERVER_ENABLE_V1 = "false";
            RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE = "true";
          };
          oldPkgEnv = {
            RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL = "10800";
          };
          oldPkgDefaultFails = capMsg;
          oldPkgHourlyFails = capMsg;
          oldPkgV1OffFails = capMsg;
          oldPkgBoundedFails = capMsg;
          oldPkgOptOutAllowed = [ ];
          timerCalendar = "*:0/30";
          intervalTypes = [
            true
            true
            true
            true
            true
            true
            true
            true
            false
            false
            false
          ];
        };
    };
    testUtxoSpentnessDefaultsEnvAssertionsAndTypes = {
      expr =
        let
          utxoEnv =
            settings:
            let
              cfg = evaluate {
                imports = [ settings ];
                services.tender-stack.rgs.mutinynet.enable = true;
              };
            in
            lib.filterAttrs (
              k: _:
              builtins.elem k [
                "RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS"
                "RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS"
                "RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS"
                "RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT"
              ]
            ) cfg.systemd.services.rgs-mutinynet.environment;
          msgs =
            settings:
            let
              cfg = evaluate {
                imports = [ settings ];
                services.tender-stack.rgs.mutinynet.enable = true;
              };
            in
            map (a: a.message) (
              lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack.rgs." a.message) cfg.assertions
            );
          admits =
            pruning:
            (builtins.tryEval (
              let
                x =
                  (evaluate {
                    services.tender-stack.rgs.mutinynet = {
                      enable = true;
                      inherit pruning;
                    };
                  }).services.tender-stack.rgs.mutinynet.pruning;
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          defaultEnv = utxoEnv { };
          enabledEnv = utxoEnv {
            services.tender-stack.rgs.mutinynet.pruning = {
              checkUtxoSpentness = true;
              utxoRecheckSecs = 0;
              utxoExclusionDelayBlocks = 2;
              utxoMaxNewAbsentPct = 100;
            };
          };
          missingCapability = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in.overrideAttrs (_: {
                passthru.tender-stack = {
                  snapshotPruning = true;
                  dualEndpoints = true;
                  configurableInterval = true;
                };
              });
              pruning.checkUtxoSpentness = true;
            };
          };
          pruningOff = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              enable = false;
              checkUtxoSpentness = true;
            };
          };
          pruningOffEnv = utxoEnv {
            services.tender-stack.rgs.mutinynet.pruning = {
              enable = false;
              checkUtxoSpentness = true;
            };
          };
          missingCapabilityPruningOff = msgs {
            services.tender-stack.rgs.mutinynet = {
              package = stand-in.overrideAttrs (_: {
                passthru.tender-stack = {
                  snapshotPruning = true;
                  dualEndpoints = true;
                  configurableInterval = true;
                };
              });
              pruning = {
                enable = false;
                checkUtxoSpentness = true;
              };
            };
          };
          pruningOffTunablesAllowed = msgs {
            services.tender-stack.rgs.mutinynet.pruning = {
              enable = false;
              checkUtxoSpentness = false;
              utxoRecheckSecs = 3600;
            };
          };
          types = map admits [
            { utxoRecheckSecs = 0; }
            { utxoExclusionDelayBlocks = 1; }
            { utxoExclusionDelayBlocks = 0; }
            { utxoMaxNewAbsentPct = 1; }
            { utxoMaxNewAbsentPct = 100; }
            { utxoMaxNewAbsentPct = 0; }
            { utxoMaxNewAbsentPct = 101; }
          ];
        };
      expected = {
        defaultEnv = { };
        enabledEnv = {
          RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS = "true";
          RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS = "0";
          RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS = "2";
          RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT = "100";
        };
        missingCapability = [
          "services.tender-stack.rgs.mutinynet.package does not support UTXO spentness checking (requires passthru.tender-stack.utxoSpentnessCheck): use this flake's rapid-gossip-sync-server package, or set services.tender-stack.rgs.mutinynet.pruning.checkUtxoSpentness = false."
        ];
        pruningOff = [ ];
        pruningOffEnv = { };
        missingCapabilityPruningOff = [ ];
        pruningOffTunablesAllowed = [ ];
        types = [
          true
          true
          false
          true
          true
          false
          false
        ];
      };
    };
  };
  mutinynetEval = evaluate {
    services.tender-stack.rgs.mutinynet = {
      enable = true;
      bindAddress = "::1";
    };
  };
  ipv6Conf = lib.last (
    lib.splitString " " mutinynetEval.systemd.services.rgs-mutinynet-http.serviceConfig.ExecStart
  );
  mutinynetFreshness =
    mutinynetEval.systemd.services.rgs-mutinynet-freshness-check.serviceConfig.ExecStart;
  signetEval = evaluate {
    services.tender-stack.rgs.signet = {
      enable = true;
      peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
    };
  };
  signetConf = lib.last (
    lib.splitString " " signetEval.systemd.services.rgs-signet-http.serviceConfig.ExecStart
  );
  signetFreshness = signetEval.systemd.services.rgs-signet-freshness-check.serviceConfig.ExecStart;
in
pkgs.runCommand "rgs-assertions" { } (
  if wrong == [ ] then
    ''
      grep -qF 'listen [::1]:38011;' ${ipv6Conf}
      grep -qF 'location ~ "^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$" {' ${ipv6Conf}
      grep -qF 'try_files /v2/$variant$ts.bin /v2/''${variant}0.bin =404;' ${ipv6Conf}
      grep -qF 'listen 127.0.0.1:58011;' ${signetConf}
      grep -qF 'v2_pruned_full="/var/lib/rgs-mutinynet/symlinks/v2/pruned/0.bin"' ${mutinynetFreshness}
      grep -qF 'initial_sync_grace=$(( max_age > 14400 ? max_age : 14400 ))' ${mutinynetFreshness}
      grep -qF 'within dual-endpoint initial-sync grace' ${mutinynetFreshness}
      grep -qF 'initial_sync_grace=$(( max_age > 14400 ? max_age : 14400 ))' ${signetFreshness}
      if grep -qF 'v2_pruned_full' ${signetFreshness}; then
        echo "unpruned signet freshness check unexpectedly required v2/pruned/0.bin" >&2
        exit 1
      fi
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
