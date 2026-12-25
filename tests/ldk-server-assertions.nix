# Spec 05: the LSP's node, the module's assertions, option types and capabilities, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  base = {
    services.lsp.ldk-server.regtest = {
      enable = true;
      rpc.passwordFile = lib.mkDefault "/run/secrets/ldk-server-regtest-rpc-password";
      lsps2 = {
        openingFeePpm = 10000;
        minOpeningFeeMsat = 0;
        minPaymentSizeMsat = lib.mkDefault 1010102;
        maxPaymentSizeMsat = 250000000;
        overProvisioningPpm = 1000000;
      };
    };
    system.stateVersion = lib.trivial.release;
  };

  configWith =
    settings:
    (pkgs.nixos [
      module
      base
      settings
    ]).config;

  # The option named first by each services.lsp.ldk-server assertion that fails.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.lsp.ldk-server." a.message
      ) (configWith settings).assertions
    );

  # Whether the password file's type admits the path.
  admitted =
    path:
    (builtins.tryEval
      (configWith { services.lsp.ldk-server.regtest.rpc.passwordFile = path; })
      .services.lsp.ldk-server.regtest.rpc.passwordFile
    ).success;

  regtest = settings: { services.lsp.ldk-server.regtest = settings; };

  # Named unlike its binaries, and without passthru.lsp, as a build that counts as upstream's.
  upstream = pkgs.runCommand "ldk-server-stand-in" { } "mkdir -p $out/bin";
  lsps2Only = upstream.overrideAttrs {
    passthru.lsp = {
      lsps2Service = true;
      lsps2Splice = false;
    };
  };

  lsps2Of = settings: (configWith (regtest settings)).services.lsp.ldk-server.regtest.lsps2;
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
      expected = [ "services.lsp.ldk-server.regtest.firewall.interfaces" ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing (regtest { bindAddress = "192.0.2.1"; } // { networking.firewall.enable = false; });
      expected = [ "services.lsp.ldk-server.regtest.bindAddress" ];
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
      expected = [ "services.lsp.ldk-server.regtest.lsps2.minPaymentSizeMsat" ];
    };
    testMinAtMax = {
      expr = failing (regtest {
        lsps2.minPaymentSizeMsat = 250000000;
      });
      expected = [ ];
    };
    testForkLsps2 = {
      expr = (lsps2Of { }).enable;
      expected = true;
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
      expected = [ "services.lsp.ldk-server.regtest.lsps2.existingClientBuys" ];
    };
    testClientTrustsLspSpliceOrFail = {
      expr = failing (regtest {
        lsps2.clientTrustsLsp = true;
      });
      expected = [ "services.lsp.ldk-server.regtest.lsps2.existingClientBuys" ];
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
      expr = failing (regtest {
        lsps2.enable = false;
      });
      expected = [ "services.lsp.ldk-server.regtest.lsps2.enable" ];
    };
    testUpstreamLsps2 = {
      expr = (lsps2Of { package = upstream; }).enable;
      expected = false;
    };
    testUpstreamSplices = {
      expr = splices (lsps2Of {
        package = upstream;
      });
      expected = [
        null
        null
      ];
    };
    testUpstream = {
      expr = failing (regtest {
        package = upstream;
        lsps2.minPaymentSizeMsat = 250000001;
      });
      expected = [ ];
    };
    testUpstreamLsps2On = {
      expr = failing (regtest {
        package = upstream;
        lsps2.enable = true;
      });
      expected = [ "services.lsp.ldk-server.regtest.lsps2.enable" ];
    };
    testUpstreamSplice = {
      expr = failing (regtest {
        package = upstream;
        lsps2.existingClientBuys = "open";
      });
      expected = [ ];
    };
    # Neither the schedule nor anything else in lsps2 is defined: none may be read.
    testUpstreamWithoutSchedule = {
      expr =
        let
          inherit
            (pkgs.nixos [
              module
              {
                services.lsp.ldk-server.regtest = {
                  enable = true;
                  package = upstream;
                  rpc.passwordFile = "/run/secrets/ldk-server-regtest-rpc-password";
                };
                system.stateVersion = lib.trivial.release;
              }
            ])
            config
            ;
        in
        builtins.seq config.systemd.services.ldk-server-regtest.serviceConfig.ExecStart.text (
          lib.filter (a: !a.assertion && lib.hasPrefix "services.lsp.ldk-server." a.message) config.assertions
        );
      expected = [ ];
    };
    testLsps2WithoutExistingClientBuys = {
      expr = failing (regtest {
        package = lsps2Only;
        lsps2.existingClientBuys = "open";
      });
      expected = [ "services.lsp.ldk-server.regtest.lsps2.existingClientBuys" ];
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
        "services.lsp.ldk-server.regtest.lsps2.inboundSpliceMinDepth"
        "services.lsp.ldk-server.regtest.lsps2.existingClientBuys"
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
        ];
      expected = [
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
      ];
      expected = [
        true
        true
        false
        false
      ];
    };
    testDefaultAutoPassword = {
      expr =
        let
          cfg =
            (pkgs.nixos [
              module
              {
                services.lsp.ldk-server.mutinynet = {
                  enable = true;
                  lsps2 = {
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
          option = cfg.services.lsp.ldk-server.mutinynet.rpc.passwordFile;
          inherit (gen)
            wantedBy
            requiredBy
            before
            restartIfChanged
            ;
          cred = cfg.systemd.services.ldk-server-mutinynet.serviceConfig.LoadCredential;
          bitcoind = cfg.services.lsp.bitcoind.mutinynet.rpc.users.ldk-server-mutinynet.passwordFile;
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
        cred = "rpc-password:/var/lib/ldk-server-mutinynet-rpc-password/password";
        bitcoind = "/var/lib/ldk-server-mutinynet-rpc-password/password";
      };
    };
    testExplicitPasswordOmitsGenerator = {
      expr =
        let
          cfg =
            (pkgs.nixos [
              module
              {
                services.lsp.ldk-server.mutinynet = {
                  enable = true;
                  rpc.passwordFile = "/run/secrets/pw";
                  lsps2 = {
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
          bitcoind = cfg.services.lsp.bitcoind.mutinynet.rpc.users.ldk-server-mutinynet.passwordFile;
        };
      expected = {
        hasGenerator = false;
        cred = "rpc-password:/run/secrets/pw";
        bitcoind = "/run/secrets/pw";
      };
    };
    # bitcoind's user takes the node's own password file.
    testRpcUserPassword = {
      expr = (configWith { }).services.lsp.bitcoind.regtest.rpc.users.ldk-server-regtest.passwordFile;
      expected = "/run/secrets/ldk-server-regtest-rpc-password";
    };
    # The node's own RPC user, limited to its calls; gossip verification only without RGS.
    testRpcUser = {
      expr = lib.mapAttrs (_: u: u.calls) (configWith { }).services.lsp.bitcoind.regtest.rpc.users;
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
          })).services.lsp.bitcoind.regtest.rpc.users.ldk-server-regtest.calls;
      expected = 11;
    };
    testNoMainnet = {
      expr =
        (pkgs.nixos [
          module
          base
        ]).options.services.lsp.ldk-server
          ? mainnet;
      expected = false;
    };
    testTestnet4AndSignetPorts = {
      expr =
        let
          cfg = configWith {
            services.lsp.ldk-server = {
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
          testnet4 = cfg.services.lsp.ldk-server.testnet4.port;
          signet = cfg.services.lsp.ldk-server.signet.port;
        };
      expected = {
        testnet4 = 49735;
        signet = 59735;
      };
    };
  };
  extraNetCfg = configWith {
    services.lsp.ldk-server = {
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
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
