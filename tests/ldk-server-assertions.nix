# Spec: specs/ldk-server-fork.md: the LSP's node, the module's assertions, option types and capabilities, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  base = {
    services.tender-stack.ldk-server.regtest = {
      enable = true;
      rpc.passwordFile = lib.mkDefault "/run/secrets/ldk-server-regtest-rpc-password";
      lsps2 = {
        enable = lib.mkDefault true;
        openingFeePpm = 10000;
        minOpeningFeeMsat = 0;
        minPaymentSizeMsat = lib.mkDefault 1010102;
        maxPaymentSizeMsat = 250000000;
        overProvisioningPpm = 1000000;
      };
    };
    system.stateVersion = lib.trivial.release;
  };

  bareConfigWith =
    settings:
    (evalNixos [
      module
      {
        services.tender-stack.ldk-server.regtest = {
          enable = true;
          rpc.passwordFile = lib.mkDefault "/run/secrets/ldk-server-regtest-rpc-password";
        };
        system.stateVersion = lib.trivial.release;
      }
      settings
    ]).config;

  bareFailing =
    settings:
    lib.filter (
      a: !a.assertion && lib.hasPrefix "services.tender-stack.ldk-server." a.message
    ) (bareConfigWith settings).assertions;

  bareFailingOpts =
    settings: map (a: lib.head (lib.splitString " " a.message)) (bareFailing settings);

  configWith =
    settings:
    (evalNixos [
      module
      base
      settings
    ]).config;

  # The option named first by each services.tender-stack.ldk-server assertion that fails.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.ldk-server." a.message
      ) (configWith settings).assertions
    );

  # Whether the password file's type admits the path.
  admitted =
    path:
    (builtins.tryEval
      (configWith { services.tender-stack.ldk-server.regtest.rpc.passwordFile = path; })
      .services.tender-stack.ldk-server.regtest.rpc.passwordFile
    ).success;

  regtest = settings: { services.tender-stack.ldk-server.regtest = settings; };

  # Named unlike its binaries, and without passthru.tender-stack, as a build that counts as upstream's.
  upstream = pkgs.runCommand "ldk-server-stand-in" { } "mkdir -p $out/bin";
  lsps2Only = upstream.overrideAttrs {
    passthru.tender-stack = {
      lsps2Service = true;
      lsps2Splice = false;
      stateGeneration = 1;
    };
  };

  lsps2Of = settings: (configWith (regtest settings)).services.tender-stack.ldk-server.regtest.lsps2;
  splices = l: [
    l.inboundSpliceMinDepth
    l.existingClientBuys
  ];

  wrong = lib.runTests {
    testDefaults = {
      expr = failing { };
      expected = [ ];
    };
    testBeyondLoopbackWithFirewall = {
      expr = failing (regtest {
        bindAddress = "0.0.0.0";
        firewall.interfaces = [ "eth1" ];
      });
      expected = [ ];
    };
    testInterfaceOnLoopback = {
      expr = failing (regtest {
        firewall.interfaces = [ "eth1" ];
      });
      expected = [ "services.tender-stack.ldk-server.regtest.firewall.interfaces" ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing (regtest { bindAddress = "192.0.2.1"; } // { networking.firewall.enable = false; });
      expected = [ "services.tender-stack.ldk-server.regtest.bindAddress" ];
    };
    testUnmanagedFirewall = {
      expr = failing (
        regtest {
          bindAddress = "::";
          firewall.managed = false;
        }
        // {
          networking.firewall.enable = false;
        }
      );
      expected = [ ];
    };
    testMinAboveMax = {
      expr = failing (regtest {
        lsps2.minPaymentSizeMsat = 250000001;
      });
      expected = [ "services.tender-stack.ldk-server.regtest.lsps2.minPaymentSizeMsat" ];
    };
    testMinAtMax = {
      expr = failing (regtest {
        lsps2.minPaymentSizeMsat = 250000000;
      });
      expected = [ ];
    };
    testForkSplices = {
      expr = splices (lsps2Of { });
      expected = [
        1
        "splice_or_fail"
      ];
    };
    testForkWithoutExistingClientBuys = {
      expr = failing (regtest {
        lsps2.existingClientBuys = null;
      });
      expected = [ "services.tender-stack.ldk-server.regtest.lsps2.existingClientBuys" ];
    };
    testClientTrustsLspSpliceOrFail = {
      expr = failing (regtest {
        lsps2.clientTrustsLsp = true;
      });
      expected = [ "services.tender-stack.ldk-server.regtest.lsps2.existingClientBuys" ];
    };
    testClientTrustsLspSpliceOrOpen = {
      expr = failing (regtest {
        lsps2 = {
          clientTrustsLsp = true;
          existingClientBuys = "splice_or_open";
        };
      });
      expected = [ ];
    };
    testForkLsps2Off = {
      expr =
        let
          hits = bareFailing (regtest {
            package = lsps2Only;
          });
          msg = (lib.head hits).message;
        in
        {
          opts = map (a: lib.head (lib.splitString " " a.message)) hits;
          instructsEnable = lib.hasInfix "lsps2.enable = true" msg;
          warnsUpstream = lib.hasInfix "ldk-server-upstream" msg;
        };
      expected = {
        opts = [ "services.tender-stack.ldk-server.regtest.lsps2.enable" ];
        instructsEnable = true;
        warnsUpstream = true;
      };
    };
    testBareDefaultsToUpstream = {
      expr =
        let
          cfg = bareConfigWith { };
        in
        {
          failing = bareFailingOpts { };
          lsps2 = cfg.services.tender-stack.ldk-server.regtest.lsps2.enable;
          isUpstream =
            cfg.services.tender-stack.ldk-server.regtest.package.drvPath
            == cfg.services.tender-stack.internal.packages.ldk-server-upstream.drvPath;
          splices = splices cfg.services.tender-stack.ldk-server.regtest.lsps2;
        };
      expected = {
        failing = [ ];
        lsps2 = false;
        isUpstream = true;
        splices = [
          null
          null
        ];
      };
    };
    testLsps2EnableDefaultsToFork = {
      expr =
        let
          cfg = configWith { };
        in
        {
          failing = failing { };
          isFork =
            cfg.services.tender-stack.ldk-server.regtest.package.drvPath
            == cfg.services.tender-stack.internal.packages.ldk-server.drvPath;
        };
      expected = {
        failing = [ ];
        isFork = true;
      };
    };
    testLsps2OptionWithoutEnableFails = {
      expr =
        let
          hits = bareFailing (regtest {
            lsps2.openingFeePpm = 10000;
          });
        in
        {
          opts = map (a: lib.head (lib.splitString " " a.message)) hits;
          instructsEnable = lib.any (a: lib.hasInfix "lsps2.enable = true" a.message) hits;
          offersRemove = lib.any (
            a: lib.hasInfix "or remove it if this node has never run the fork" a.message
          ) hits;
          warnsUpstream = lib.any (a: lib.hasInfix "ldk-server-upstream" a.message) hits;
        };
      expected = {
        opts = [ "services.tender-stack.ldk-server.regtest.lsps2.openingFeePpm" ];
        instructsEnable = true;
        offersRemove = true;
        warnsUpstream = true;
      };
    };
    testLsps2DefaultedOptionWithoutEnableFails = {
      expr = [
        (bareFailingOpts (regtest {
          lsps2.minChannelLifetime = 4320;
        }))
        (bareFailingOpts (regtest {
          lsps2.advertiseService = false;
        }))
        (bareFailingOpts (regtest {
          lsps2.existingClientBuys = "open";
        }))
      ];
      expected = [
        [ "services.tender-stack.ldk-server.regtest.lsps2.minChannelLifetime" ]
        [ "services.tender-stack.ldk-server.regtest.lsps2.advertiseService" ]
        [ "services.tender-stack.ldk-server.regtest.lsps2.existingClientBuys" ]
      ];
    };
    testUpstreamSplices = {
      expr = splices (lsps2Of {
        package = upstream;
        lsps2.enable = lib.mkForce false;
      });
      expected = [
        null
        null
      ];
    };
    testUpstream = {
      expr = failing (regtest {
        package = upstream;
        lsps2 = {
          enable = lib.mkForce false;
          minPaymentSizeMsat = 250000001;
        };
      });
      expected = [
        "services.tender-stack.ldk-server.regtest.lsps2.maxPaymentSizeMsat"
        "services.tender-stack.ldk-server.regtest.lsps2.minOpeningFeeMsat"
        "services.tender-stack.ldk-server.regtest.lsps2.minPaymentSizeMsat"
        "services.tender-stack.ldk-server.regtest.lsps2.openingFeePpm"
        "services.tender-stack.ldk-server.regtest.lsps2.overProvisioningPpm"
      ];
    };
    testUpstreamLsps2On = {
      expr = failing (regtest {
        package = upstream;
        lsps2.enable = true;
      });
      expected = [ "services.tender-stack.ldk-server.regtest.lsps2.enable" ];
    };
    testUpstreamSplice = {
      expr = failing (regtest {
        package = upstream;
        lsps2 = {
          enable = lib.mkForce false;
          existingClientBuys = "open";
        };
      });
      expected = [
        "services.tender-stack.ldk-server.regtest.lsps2.existingClientBuys"
        "services.tender-stack.ldk-server.regtest.lsps2.maxPaymentSizeMsat"
        "services.tender-stack.ldk-server.regtest.lsps2.minOpeningFeeMsat"
        "services.tender-stack.ldk-server.regtest.lsps2.minPaymentSizeMsat"
        "services.tender-stack.ldk-server.regtest.lsps2.openingFeePpm"
        "services.tender-stack.ldk-server.regtest.lsps2.overProvisioningPpm"
      ];
    };
    testUpstreamWithoutSchedule = {
      expr =
        let
          cfg = bareConfigWith (regtest {
            package = upstream;
          });
        in
        builtins.seq cfg.systemd.services.ldk-server-regtest.serviceConfig.ExecStart.text (
          lib.filter (
            a: !a.assertion && lib.hasPrefix "services.tender-stack.ldk-server." a.message
          ) cfg.assertions
        );
      expected = [ ];
    };
    testAnnouncementAddressesWithoutAliasFails = {
      expr = bareFailingOpts (regtest {
        announcementAddresses = [ "192.0.2.1:9735" ];
      });
      expected = [ "services.tender-stack.ldk-server.regtest.announcementAddresses" ];
    };
    testPrunedBitcoind = {
      expr = [
        (bareFailingOpts { services.tender-stack.bitcoind.regtest.prune = 550; })
        (bareFailingOpts {
          services.tender-stack = {
            ldk-server.regtest.rgsServerUrl = "http://127.0.0.1:18011/snapshot/v2/";
            bitcoind.regtest.prune = 550;
          };
        })
      ];
      expected = [
        [ "services.tender-stack.ldk-server.regtest" ]
        [ ]
      ];
    };
    testAnnouncementAddressesMultipleDnsFails = {
      expr = [
        (bareFailingOpts (regtest {
          alias = "lsp";
          announcementAddresses = [
            "a.example.test:9735"
            "b.example.test:9735"
          ];
        }))
        (bareFailingOpts (regtest {
          alias = "lsp";
          announcementAddresses = [
            "a.example.test:9735"
            "192.0.2.1:9735"
            "[2001:db8::1]:9735"
            "${lib.strings.replicate 56 "a"}.onion:9735"
          ];
        }))
      ];
      expected = [
        [ "services.tender-stack.ldk-server.regtest.announcementAddresses" ]
        [ ]
      ];
    };
    testAnnouncementAddressesTypes = {
      expr =
        let
          admits =
            v:
            (builtins.tryEval (
              let
                x =
                  (bareConfigWith (regtest {
                    announcementAddresses = [ v ];
                  })).services.tender-stack.ldk-server.regtest.announcementAddresses;
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          valid = map admits [
            "192.0.2.1:9735"
            "[2001:db8::1]:9735"
            "${lib.strings.replicate 56 "a"}.onion:9735"
            "lsp.example.test:9735"
          ];
          invalid = map admits [
            "999.0.0.1:9735"
            "192.0.2.1:0"
            "192.0.2.1:65536"
            "[fe80::1]:9735"
            "short.onion:9735"
            "not-a-socket"
          ];
        };
      expected = {
        valid = lib.replicate 4 true;
        invalid = lib.replicate 6 false;
      };
    };
    testGrpcTlsHostsTypes = {
      expr =
        let
          admits =
            v:
            (builtins.tryEval (
              let
                x =
                  (bareConfigWith (regtest {
                    grpc.tlsHosts = [ v ];
                  })).services.tender-stack.ldk-server.regtest.grpc.tlsHosts;
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          valid = map admits [
            "Lsp.Example.Test"
            "fd00::1"
            "127.0.0.1"
            "localhost"
          ];
          invalid = map admits [
            "999.0.0.1"
            "::ffff:127.0.0.1"
            "fe80::1"
            "bad host"
            "foo.123"
          ];
        };
      expected = {
        valid = lib.replicate 4 true;
        invalid = lib.replicate 5 false;
      };
    };
    testLsps2WithoutExistingClientBuys = {
      expr = failing (regtest {
        package = lsps2Only;
        lsps2.existingClientBuys = "open";
      });
      expected = [ "services.tender-stack.ldk-server.regtest.lsps2.existingClientBuys" ];
    };
    testLsps2WithoutSplice = {
      expr = [
        (failing (regtest {
          package = lsps2Only;
        }))
        (lsps2Of { package = lsps2Only; }).enable
        (splices (lsps2Of {
          package = lsps2Only;
        }))
      ];
      expected = [
        [ ]
        true
        [
          null
          null
        ]
      ];
    };
    testLsps2WithoutSpliceSet = {
      expr = failing (regtest {
        package = lsps2Only;
        lsps2 = {
          inboundSpliceMinDepth = 1;
          existingClientBuys = "splice_or_fail";
        };
      });
      expected = [
        "services.tender-stack.ldk-server.regtest.lsps2.inboundSpliceMinDepth"
        "services.tender-stack.ldk-server.regtest.lsps2.existingClientBuys"
      ];
    };
    testRemoteBitcoindWithoutPasswordFileFails = {
      expr = failing (regtest {
        rpc.passwordFile = null;
        bitcoind.remote = {
          address = "192.0.2.10";
          port = 18443;
          user = "ldk-remote";
        };
      });
      expected = [ "services.tender-stack.ldk-server.regtest.bitcoind.remote" ];
    };
    testRemoteBitcoindIpv6Fails = {
      expr = failing (regtest {
        rpc.passwordFile = "/run/secrets/ldk-rpc-password";
        bitcoind.remote = {
          address = "fd00::1";
          port = 18443;
          user = "ldk-remote";
        };
      });
      expected = [ "services.tender-stack.ldk-server.regtest.bitcoind.remote.address" ];
    };
    testRemoteBitcoind = {
      expr =
        let
          settings = {
            services.tender-stack.bitcoind.regtest.prune = 550;
            services.tender-stack.ldk-server.regtest = {
              rpc.passwordFile = "/run/secrets/ldk-rpc-password";
              bitcoind.remote = {
                address = "192.0.2.10";
                port = 18443;
                user = "ldk-remote";
              };
            };
          };
          cfg = bareConfigWith settings;
          svc = cfg.systemd.services.ldk-server-regtest;
        in
        {
          failing = bareFailingOpts settings;
          localBitcoindEnabled = cfg.services.tender-stack.bitcoind.regtest.enable;
          hasAutoPassword = cfg.systemd.services ? ldk-server-regtest-rpc-password;
          inherit (svc) wants after;
          credential = svc.serviceConfig.LoadCredential;
        };
      expected = {
        failing = [ ];
        localBitcoindEnabled = false;
        hasAutoPassword = false;
        wants = [ ];
        after = [ ];
        credential = [ "rpc-password:/run/secrets/ldk-rpc-password" ];
      };
    };
    testRemoteBitcoindTypes = {
      expr =
        let
          admits =
            overrides:
            (builtins.tryEval (
              let
                x =
                  (bareConfigWith (regtest {
                    rpc.passwordFile = "/run/secrets/ldk-rpc-password";
                    bitcoind.remote = {
                      address = "192.0.2.10";
                      port = 18443;
                      user = "ldk-remote";
                    }
                    // overrides;
                  })).services.tender-stack.ldk-server.regtest.bitcoind.remote;
              in
              builtins.deepSeq x x
            )).success;
        in
        map admits [
          { }
          { user = "a:b"; }
          { user = "__cookie__"; }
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
        false
        false
      ];
    };
    testBinaries = {
      expr =
        let
          config = configWith (regtest {
            package = upstream;
          });
          # hasInfix matches by regex, which takes no store path's context.
          has =
            needle: text:
            lib.hasInfix (builtins.unsafeDiscardStringContext needle) (
              builtins.unsafeDiscardStringContext text
            );
        in
        [
          (has "exec ${upstream}/bin/ldk-server /nix/store/" config.systemd.services.ldk-server-regtest.serviceConfig.ExecStart.text)
          (lib.any (
            p: p.name == "ldk-server-cli-regtest" && has "${upstream}/bin/ldk-server-cli --config" p.text
          ) config.environment.systemPackages)
          (lib.any (
            p:
            p.name == "ldk-server-export-seed-regtest"
            && has "runuser -u ldk-server-regtest --" p.text
            && has "/var/lib/ldk-server-regtest/keys_mnemonic" p.text
          ) config.environment.systemPackages)
          (!(lib.any (p: p.name == "ldk-server-export-seed-mutinynet") config.environment.systemPackages))
        ];
      expected = [
        true
        true
        true
        true
      ];
    };
    testPasswordFileTypes = {
      expr = map admitted [
        null
        "/run/secrets/ldk-server-regtest-rpc-password"
        "/nix/store/00000000000000000000000000000000-password"
        "run/secrets/password"
        "/run/secrets/%n-rpc-password"
      ];
      expected = [
        true
        true
        false
        false
        false
      ];
    };
    testDefaultAutoPassword = {
      expr =
        let
          cfg =
            (evalNixos [
              module
              {
                services.tender-stack.ldk-server.mutinynet = {
                  enable = true;
                  lsps2 = {
                    enable = true;
                    openingFeePpm = 10000;
                    minOpeningFeeMsat = 0;
                    minPaymentSizeMsat = 1010102;
                    maxPaymentSizeMsat = 250000000;
                    overProvisioningPpm = 1000000;
                  };
                };
                system.stateVersion = lib.trivial.release;
              }
            ]).config;
          gen = cfg.systemd.services.ldk-server-mutinynet-rpc-password;
        in
        {
          option = cfg.services.tender-stack.ldk-server.mutinynet.rpc.passwordFile;
          inherit (gen)
            wantedBy
            requiredBy
            before
            restartIfChanged
            ;
          cred = cfg.systemd.services.ldk-server-mutinynet.serviceConfig.LoadCredential;
          bitcoind = cfg.services.tender-stack.bitcoind.mutinynet.rpc.users.ldk-server-mutinynet.passwordFile;
        };
      expected = {
        option = null;
        wantedBy = [ "bitcoind-mutinynet.service" ];
        requiredBy = [ "ldk-server-mutinynet.service" ];
        before = [
          "bitcoind-mutinynet.service"
          "ldk-server-mutinynet.service"
        ];
        restartIfChanged = false;
        cred = [ "rpc-password:/var/lib/ldk-server-mutinynet-rpc-password/password" ];
        bitcoind = "/var/lib/ldk-server-mutinynet-rpc-password/password";
      };
    };
    testExplicitPasswordOmitsGenerator = {
      expr =
        let
          cfg =
            (evalNixos [
              module
              {
                services.tender-stack.ldk-server.mutinynet = {
                  enable = true;
                  rpc.passwordFile = "/run/secrets/pw";
                  lsps2 = {
                    enable = true;
                    openingFeePpm = 10000;
                    minOpeningFeeMsat = 0;
                    minPaymentSizeMsat = 1010102;
                    maxPaymentSizeMsat = 250000000;
                    overProvisioningPpm = 1000000;
                  };
                };
                system.stateVersion = lib.trivial.release;
              }
            ]).config;
        in
        {
          hasGenerator = cfg.systemd.services ? ldk-server-mutinynet-rpc-password;
          cred = cfg.systemd.services.ldk-server-mutinynet.serviceConfig.LoadCredential;
          bitcoind = cfg.services.tender-stack.bitcoind.mutinynet.rpc.users.ldk-server-mutinynet.passwordFile;
        };
      expected = {
        hasGenerator = false;
        cred = [ "rpc-password:/run/secrets/pw" ];
        bitcoind = "/run/secrets/pw";
      };
    };
    # bitcoind's user takes the node's own password file.
    testRpcUserPassword = {
      expr =
        (configWith { }).services.tender-stack.bitcoind.regtest.rpc.users.ldk-server-regtest.passwordFile;
      expected = "/run/secrets/ldk-server-regtest-rpc-password";
    };
    # The node's own RPC user, limited to its calls; gossip verification only without RGS.
    testRpcUser = {
      expr =
        lib.mapAttrs (_: u: u.calls)
          (configWith { }).services.tender-stack.bitcoind.regtest.rpc.users;
      expected = {
        ldk-server-regtest = [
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
          "getblockhash"
          "gettxout"
        ];
      };
    };
    testRpcUserWithRgs = {
      expr =
        lib.length
          (configWith (regtest {
            rgsServerUrl = "http://127.0.0.1:18011/snapshot/v2/";
          })).services.tender-stack.bitcoind.regtest.rpc.users.ldk-server-regtest.calls;
      expected = 11;
    };
    testNoMainnet = {
      expr =
        (evalNixos [
          module
          base
        ]).options.services.tender-stack.ldk-server
          ? mainnet;
      expected = false;
    };
    testTestnet4AndSignetPorts = {
      expr =
        let
          cfg = configWith {
            services.tender-stack.ldk-server = {
              testnet4 = {
                enable = true;
                package = upstream;
              };
              signet = {
                enable = true;
                package = upstream;
              };
            };
          };
        in
        {
          testnet4 = cfg.services.tender-stack.ldk-server.testnet4.port;
          signet = cfg.services.tender-stack.ldk-server.signet.port;
        };
      expected = {
        testnet4 = 49735;
        signet = 59735;
      };
    };
    testPackageCapabilities = {
      expr =
        let
          pkgsInternal = (configWith { }).services.tender-stack.internal.packages;
        in
        {
          fork = pkgsInternal.ldk-server.tender-stack;
          upstream = pkgsInternal.ldk-server-upstream.tender-stack;
        };
      expected = {
        fork = {
          lsps2Service = true;
          lsps2Splice = true;
          lsps2FundingCoins = true;
          lsps2RequireToken = true;
          stateGeneration = 6;
        };
        upstream = {
          lsps2Service = false;
          lsps2Splice = false;
          lsps2FundingCoins = false;
          lsps2RequireToken = false;
          stateGeneration = 0;
        };
      };
    };
    testRequireTokenFile = {
      expr =
        let
          admitsToken =
            path:
            (builtins.tryEval
              (configWith (regtest {
                lsps2.requireTokenFile = path;
              })).services.tender-stack.ldk-server.regtest.lsps2.requireTokenFile
            ).success;
          withToken = configWith (regtest {
            lsps2.requireTokenFile = "/run/secrets/lsps2-token";
          });
        in
        {
          passing = failing (regtest {
            lsps2.requireTokenFile = "/run/secrets/lsps2-token";
          });
          creds = withToken.systemd.services.ldk-server-regtest.serviceConfig.LoadCredential;
          withoutCapability = failing (regtest {
            package = lsps2Only;
            lsps2.requireTokenFile = "/run/secrets/lsps2-token";
          });
          withoutLsps2 = bareFailingOpts (regtest {
            lsps2.requireTokenFile = "/run/secrets/lsps2-token";
          });
          types = map admitsToken [
            null
            "/run/secrets/lsps2-token"
            "/nix/store/00000000000000000000000000000000-token"
            "run/secrets/lsps2-token"
            "/run/secrets/%n-token"
          ];
        };
      expected = {
        passing = [ ];
        creds = [
          "rpc-password:/run/secrets/ldk-server-regtest-rpc-password"
          "lsps2-require-token:/run/secrets/lsps2-token"
        ];
        withoutCapability = [ "services.tender-stack.ldk-server.regtest.lsps2.requireTokenFile" ];
        withoutLsps2 = [ "services.tender-stack.ldk-server.regtest.lsps2.requireTokenFile" ];
        types = [
          true
          true
          false
          false
          false
        ];
      };
    };
    testUtxoPoolAssertions = {
      expr =
        let
          validPool = {
            enable = true;
            targetUtxoSats = 500000;
            maxFeeRateSatPerVb = 25;
          };
          defaults = (configWith { }).services.tender-stack.ldk-server.regtest.utxoPool;
        in
        {
          defaultEnable = defaults.enable;
          defaultAllowLast = defaults.allowSplitLastConfirmedCoin;
          defaultMin = defaults.minUtxoCount;
          defaultTarget = defaults.targetUtxoCount;
          defaultMaxTotal = defaults.maxTotalFeeSats;
          defaultMaxDaily = defaults.maxDailyFeeSats;
          defaultInterval = defaults.interval;
          defaultDryRun = defaults.dryRun;
          valid = failing (regtest {
            utxoPool = validPool;
          });
          missingRequired = failing (regtest {
            utxoPool.enable = true;
          });
          withoutLsps2 = bareFailingOpts (regtest {
            utxoPool = validPool;
          });
          withoutCapability = failing (regtest {
            package = lsps2Only;
            utxoPool = validPool;
          });
          targetNotAboveMin = failing (regtest {
            utxoPool = validPool // {
              minUtxoCount = 10;
              targetUtxoCount = 10;
            };
          });
          dailyBelowTotal = failing (regtest {
            utxoPool = validPool // {
              maxTotalFeeSats = 50000;
              maxDailyFeeSats = 40000;
            };
          });
        };
      expected = {
        defaultEnable = false;
        defaultAllowLast = false;
        defaultMin = 4;
        defaultTarget = 10;
        defaultMaxTotal = 50000;
        defaultMaxDaily = 250000;
        defaultInterval = "5m";
        defaultDryRun = false;
        valid = [ ];
        missingRequired = [
          "services.tender-stack.ldk-server.regtest.utxoPool.targetUtxoSats"
          "services.tender-stack.ldk-server.regtest.utxoPool.maxFeeRateSatPerVb"
        ];
        withoutLsps2 = [ "services.tender-stack.ldk-server.regtest.utxoPool.enable" ];
        withoutCapability = [ "services.tender-stack.ldk-server.regtest.utxoPool.enable" ];
        targetNotAboveMin = [ "services.tender-stack.ldk-server.regtest.utxoPool.targetUtxoCount" ];
        dailyBelowTotal = [ "services.tender-stack.ldk-server.regtest.utxoPool.maxDailyFeeSats" ];
      };
    };
    testUtxoPoolBounds = {
      expr =
        let
          admits =
            field: val:
            (builtins.tryEval (
              let
                x =
                  (configWith (regtest {
                    utxoPool.${field} = val;
                  })).services.tender-stack.ldk-server.regtest.utxoPool.${field};
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          minUtxoCount = map (admits "minUtxoCount") [
            0
            1
            49
            50
          ];
          targetUtxoCount = map (admits "targetUtxoCount") [
            1
            2
            50
            51
          ];
          targetUtxoSats = map (admits "targetUtxoSats") [
            null
            9999
            10000
            1000000000
            1000000001
          ];
          maxFeeRateSatPerVb = map (admits "maxFeeRateSatPerVb") [
            null
            0
            1
            500
            501
          ];
          maxTotalFeeSats = map (admits "maxTotalFeeSats") [
            499
            500
            10000000
            10000001
          ];
          maxDailyFeeSats = map (admits "maxDailyFeeSats") [
            499
            500
            50000000
            50000001
          ];
          interval = map (admits "interval") [
            "30s"
            "5m"
            "2h"
            "0s"
            "5d"
            "abc"
          ];
        };
      expected = {
        minUtxoCount = [
          false
          true
          true
          false
        ];
        targetUtxoCount = [
          false
          true
          true
          false
        ];
        targetUtxoSats = [
          true
          false
          true
          true
          false
        ];
        maxFeeRateSatPerVb = [
          true
          false
          true
          true
          false
        ];
        maxTotalFeeSats = [
          false
          true
          true
          false
        ];
        maxDailyFeeSats = [
          false
          true
          true
          false
        ];
        interval = [
          true
          true
          true
          false
          false
          false
        ];
      };
    };
    testUtxoPoolUnits = {
      expr =
        let
          disabledCfg = configWith { };
          enabledCfg = configWith (regtest {
            utxoPool = {
              enable = true;
              targetUtxoSats = 500000;
              maxFeeRateSatPerVb = 25;
              interval = "10m";
              dryRun = true;
            };
          });
          mutinynetCfg =
            (evalNixos [
              module
              {
                services.tender-stack.ldk-server.mutinynet = {
                  enable = true;
                  rpc.passwordFile = "/run/secrets/rpc";
                  lsps2 = {
                    enable = true;
                    openingFeePpm = 10000;
                    minOpeningFeeMsat = 0;
                    minPaymentSizeMsat = 1010102;
                    maxPaymentSizeMsat = 250000000;
                    overProvisioningPpm = 1000000;
                  };
                  utxoPool = {
                    enable = true;
                    targetUtxoSats = 500000;
                    maxFeeRateSatPerVb = 25;
                  };
                };
                system.stateVersion = lib.trivial.release;
              }
            ]).config;
          svc = enabledCfg.systemd.services.tender-stack-utxo-pool-regtest;
          timer = enabledCfg.systemd.timers.tender-stack-utxo-pool-regtest;
          execStr = builtins.unsafeDiscardStringContext svc.serviceConfig.ExecStart;
        in
        {
          absentWhenDisabled = !(disabledCfg.systemd.services ? tender-stack-utxo-pool-regtest);
          timerAbsentWhenDisabled = !(disabledCfg.systemd.timers ? tender-stack-utxo-pool-regtest);
          inherit (svc) after;
          conditions = svc.unitConfig.ConditionPathExists;
          mutinynetConditions =
            mutinynetCfg.systemd.services.tender-stack-utxo-pool-mutinynet.unitConfig.ConditionPathExists;
          dynamicUser = svc.serviceConfig.DynamicUser;
          stateDirectory = svc.serviceConfig.StateDirectory;
          creds = svc.serviceConfig.LoadCredential;
          families = svc.serviceConfig.RestrictAddressFamilies;
          hasDryRun = lib.hasInfix ''"--dry-run"'' execStr;
          hasMacaroonFile = lib.hasInfix ''"--macaroon-file" "/run/credentials/tender-stack-utxo-pool-regtest.service/macaroon"'' execStr;
          hasBaseUrl = lib.hasInfix ''"--base-url" "127.0.0.1:13536"'' execStr;
          hasStatusFile = lib.hasInfix ''"--status-file" "/var/lib/tender-stack-utxo-pool-regtest/last-run.json"'' execStr;
          timerInterval = timer.timerConfig.OnUnitActiveSec;
          stateRegistered =
            lib.elem "/var/lib/tender-stack-utxo-pool-regtest" enabledCfg.services.tender-stack.internal.stateDirectories
            && lib.elem "/var/lib/private/tender-stack-utxo-pool-regtest" enabledCfg.services.tender-stack.internal.stateDirectories;
        };
      expected = {
        absentWhenDisabled = true;
        timerAbsentWhenDisabled = true;
        after = [ "ldk-server-regtest.service" ];
        conditions = [
          "/var/lib/ldk-server-regtest/regtest/macaroons/utxo-split.macaroon"
          "/var/lib/ldk-server-regtest/tls.crt"
        ];
        mutinynetConditions = [
          "/var/lib/ldk-server-mutinynet/signet/macaroons/utxo-split.macaroon"
          "/var/lib/ldk-server-mutinynet/tls.crt"
        ];
        dynamicUser = true;
        stateDirectory = "tender-stack-utxo-pool-regtest";
        creds = [
          "macaroon:/var/lib/ldk-server-regtest/regtest/macaroons/utxo-split.macaroon"
          "tls-cert:/var/lib/ldk-server-regtest/tls.crt"
        ];
        families = [
          "AF_INET"
          "AF_INET6"
        ];
        hasDryRun = true;
        hasMacaroonFile = true;
        hasBaseUrl = true;
        hasStatusFile = true;
        timerInterval = "10m";
        stateRegistered = true;
      };
    };
    testStateGenerationAndGuard = {
      expr =
        let
          forkCfg = configWith { };
          upstreamCfg = bareConfigWith { };
          badGenNeg = failing (regtest {
            package = lsps2Only.overrideAttrs {
              passthru.tender-stack = {
                lsps2Service = true;
                lsps2Splice = false;
                stateGeneration = -1;
              };
            };
          });
          badGenType = failing (regtest {
            package = lsps2Only.overrideAttrs {
              passthru.tender-stack = {
                lsps2Service = true;
                lsps2Splice = false;
                stateGeneration = "6";
              };
            };
          });
          badGenTooLarge = failing (regtest {
            package = lsps2Only.overrideAttrs {
              passthru.tender-stack = {
                lsps2Service = true;
                lsps2Splice = false;
                stateGeneration = 1000000000;
              };
            };
          });
          missingForkGen = failing (regtest {
            package = upstream.overrideAttrs {
              passthru.tender-stack = {
                lsps2Service = true;
                lsps2Splice = false;
              };
            };
          });
          badUpstreamGen = bareFailingOpts (regtest {
            package = upstream.overrideAttrs {
              passthru.tender-stack = {
                lsps2Service = false;
                stateGeneration = 3;
              };
            };
          });
        in
        {
          forkGen = forkCfg.services.tender-stack.ldk-server.regtest.package.tender-stack.stateGeneration;
          upstreamGen =
            upstreamCfg.services.tender-stack.ldk-server.regtest.package.tender-stack.stateGeneration;
          inherit
            badGenNeg
            badGenType
            badGenTooLarge
            missingForkGen
            badUpstreamGen
            ;
        };
      expected = {
        forkGen = 6;
        upstreamGen = 0;
        badGenNeg = [ "services.tender-stack.ldk-server.regtest.package" ];
        badGenType = [ "services.tender-stack.ldk-server.regtest.package" ];
        badGenTooLarge = [ "services.tender-stack.ldk-server.regtest.package" ];
        missingForkGen = [ "services.tender-stack.ldk-server.regtest.package" ];
        badUpstreamGen = [ "services.tender-stack.ldk-server.regtest.package" ];
      };
    };
  };
  extraNetCfg = configWith {
    services.tender-stack.ldk-server = {
      testnet4 = {
        enable = true;
        package = upstream;
      };
      signet = {
        enable = true;
        package = upstream;
      };
    };
  };
  testnet4Start = extraNetCfg.systemd.services.ldk-server-testnet4.serviceConfig.ExecStart;
  signetStart = extraNetCfg.systemd.services.ldk-server-signet.serviceConfig.ExecStart;
  ipv6Start =
    (configWith (regtest {
      bindAddress = "::1";
    })).systemd.services.ldk-server-regtest.serviceConfig.ExecStart;
  fullCfg = configWith (regtest {
    alias = "public-lsp";
    announcementAddresses = [
      "192.0.2.1:9735"
      "[2001:db8::1]:9735"
    ];
    lsps2 = {
      advertiseService = true;
      requireTokenFile = "/run/secrets/lsps2-token";
    };
    utxoPool = {
      enable = true;
      minUtxoCount = 4;
      targetUtxoCount = 10;
      targetUtxoSats = 500000;
      maxFeeRateSatPerVb = 25;
      maxTotalFeeSats = 50000;
      maxDailyFeeSats = 250000;
    };
    zeroFeeCommitments = false;
    logLevel = "Debug";
    grpc = {
      port = 13599;
      tlsHosts = [
        "Lsp.Example.Test"
        "fd00::1"
      ];
    };
  });
  fullStart = fullCfg.systemd.services.ldk-server-regtest.serviceConfig.ExecStart;
  fullPre = fullCfg.systemd.services.ldk-server-regtest.serviceConfig.ExecStartPre;
  bareCfg = bareConfigWith { };
  bareStart = bareCfg.systemd.services.ldk-server-regtest.serviceConfig.ExecStart;
  barePre = bareCfg.systemd.services.ldk-server-regtest.serviceConfig.ExecStartPre;
  mutinynetCfg =
    (evalNixos [
      module
      {
        services.tender-stack.ldk-server.mutinynet = {
          enable = true;
          rpc.passwordFile = "/run/secrets/rpc";
          lsps2 = {
            enable = true;
            openingFeePpm = 10000;
            minOpeningFeeMsat = 0;
            minPaymentSizeMsat = 1010102;
            maxPaymentSizeMsat = 250000000;
            overProvisioningPpm = 1000000;
          };
        };
        system.stateVersion = lib.trivial.release;
      }
    ]).config;
  mutinynetGuard = lib.head mutinynetCfg.systemd.services.ldk-server-mutinynet.serviceConfig.ExecStartPre;
  remoteStart =
    (bareConfigWith (regtest {
      rpc.passwordFile = "/run/secrets/ldk-rpc-password";
      bitcoind.remote = {
        address = "192.0.2.10";
        port = 18443;
        user = "ldk-remote";
      };
    })).systemd.services.ldk-server-regtest.serviceConfig.ExecStart;
in
pkgs.runCommand "ldk-server-assertions" { } (
  if wrong == [ ] then
    ''
      conf=$(awk '/^exec / { print $NF }' ${ipv6Start})
      grep -qx 'listening_addresses = \["\[::1\]:19735"\]' "$conf"
      t4conf=$(awk '/^exec / { print $NF }' ${testnet4Start})
      grep -qx 'network = "testnet4"' "$t4conf"
      grep -qx 'listening_addresses = \["127.0.0.1:49735"\]' "$t4conf"
      grep -qx 'grpc_service_address = "127.0.0.1:43536"' "$t4conf"
      sgconf=$(awk '/^exec / { print $NF }' ${signetStart})
      grep -qx 'network = "signet"' "$sgconf"
      grep -qx 'listening_addresses = \["127.0.0.1:59735"\]' "$sgconf"
      grep -qx 'grpc_service_address = "127.0.0.1:53536"' "$sgconf"
      fconf=$(awk '/^exec / { print $NF }' ${fullStart})
      grep -qx 'announcement_addresses = \["192.0.2.1:9735", "\[2001:db8::1\]:9735"\]' "$fconf"
      grep -qx 'advertise_service = true' "$fconf"
      grep -qx 'enable_zero_fee_commitments = false' "$fconf"
      grep -qx 'level = "Debug"' "$fconf"
      grep -qx 'grpc_service_address = "127.0.0.1:13599"' "$fconf"
      grep -qx 'hosts = \["Lsp.Example.Test", "fd00::1"\]' "$fconf"
      grep -qx '\[wallet\.utxo_split\]' "$fconf"
      grep -qx 'enabled = true' "$fconf"
      grep -qx 'min_utxo_count = 4' "$fconf"
      grep -qx 'target_utxo_count = 10' "$fconf"
      grep -qx 'target_utxo_sats = 500000' "$fconf"
      grep -qx 'max_fee_rate_sat_per_vb = 25' "$fconf"
      grep -qx 'max_total_fee_sats = 50000' "$fconf"
      grep -qx 'max_daily_fee_sats = 250000' "$fconf"
      grep -qx 'allow_split_last_confirmed_coin = false' "$fconf"
      if grep -q 'require_token' "$fconf"; then exit 1; fi
      grep -q 'LDK_SERVER_LSPS2_REQUIRE_TOKEN' ${fullStart}
      grep -q 'lsps2-require-token credential is empty' ${fullStart}
      [ "${toString (builtins.length fullPre)}" = "2" ]
      case "${builtins.elemAt fullPre 0}" in
        *-ldk-server-regtest-tls-check) ;;
        *) echo "unexpected ExecStartPre[0]: ${builtins.elemAt fullPre 0}" >&2; exit 1 ;;
      esac
      case "${builtins.elemAt fullPre 1}" in
        *-ldk-server-regtest-state-guard) ;;
        *) echo "unexpected ExecStartPre[1]: ${builtins.elemAt fullPre 1}" >&2; exit 1 ;;
      esac
      grep -q 'configured_flavour=fork' ${builtins.elemAt fullPre 1}
      grep -q 'configured_generation=6' ${builtins.elemAt fullPre 1}
      bconf=$(awk '/^exec / { print $NF }' ${bareStart})
      if grep -q '^\[tls\]' "$bconf"; then exit 1; fi
      if grep -q '^\[liquidity' "$bconf"; then exit 1; fi
      if grep -q '^\[wallet' "$bconf"; then exit 1; fi
      if grep -q 'LDK_SERVER_LSPS2_REQUIRE_TOKEN' ${bareStart}; then exit 1; fi
      [ "${toString (builtins.length barePre)}" = "1" ]
      case "${builtins.elemAt barePre 0}" in
        *-ldk-server-regtest-state-guard) ;;
        *) echo "unexpected bare ExecStartPre[0]: ${builtins.elemAt barePre 0}" >&2; exit 1 ;;
      esac
      grep -q 'configured_flavour=upstream' ${builtins.elemAt barePre 0}
      grep -q 'configured_generation=0' ${builtins.elemAt barePre 0}
      grep -q '/var/lib/ldk-server-mutinynet/signet' ${mutinynetGuard}
      rconf=$(awk '/^exec / { print $NF }' ${remoteStart})
      grep -qx 'rpc_address = "192.0.2.10:18443"' "$rconf"
      grep -qx 'rpc_user = "ldk-remote"' "$rconf"
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
