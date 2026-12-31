# Spec: specs/architecture.md: bitcoind, the module's assertions, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  configWith =
    settings:
    (evalNixos [
      module
      settings
      { system.stateVersion = lib.trivial.release; }
    ]).config;

  # The option named first by each services.tender-stack.bitcoind assertion that fails.
  failingWith =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.bitcoind." a.message
      ) (configWith settings).assertions
    );

  # The same, for these mainnet RPC settings.
  failing =
    rpc:
    failingWith {
      services.tender-stack.bitcoind.mainnet = {
        enable = true;
        inherit rpc;
      };
    };

  # Stands for any build that declares no capability, as upstream's.
  stock = pkgs.writeShellScriptBin "bitcoind" "";
  withBlockTime = stock.overrideAttrs { passthru.tender-stack.signetBlockTime = true; };

  network = name: settings: {
    services.tender-stack.bitcoind.${name} = {
      enable = true;
    }
    // settings;
  };

  # Whether the network's unit passes -disablewallet, with these settings.
  disablesWallet =
    name: settings:
    lib.elem "-disablewallet" (
      lib.filter lib.isString (
        builtins.split "[[:space:]]+"
          (configWith (network name settings)).systemd.services."bitcoind-${name}".serviceConfig.ExecStart
      )
    );
  # The unit's -rpcbind arguments, and whether its start waits for an address, with these RPC settings.
  bindsWith =
    rpc:
    let
      unit =
        (configWith (network "regtest" { inherit rpc; })).systemd.services.bitcoind-regtest.serviceConfig;
    in
    {
      binds = lib.filter (a: lib.isString a && lib.hasPrefix "-rpcbind=" a) (
        builtins.split "[[:space:]]+" unit.ExecStart
      );
      waits = lib.any (lib.hasInfix "await-binds") (lib.toList (unit.ExecStartPre or [ ]));
    };
  defaultPackage = name: (configWith { }).services.tender-stack.bitcoind.${name}.package;

  users =
    names:
    lib.genAttrs names (_: {
      passwordHMAC = "00$" + lib.strings.replicate 64 "0";
      calls = [ "getblockcount" ];
    });

  wrong = lib.runTests {
    testPlainName = {
      expr = failing { users = users [ "ldk_server-1" ]; };
      expected = [ ];
    };
    # rpcauth splits on every colon, so Core would refuse to start.
    testColon = {
      expr = failing { users = users [ "a:b" ]; };
      expected = [ "services.tender-stack.bitcoind.mainnet.rpc.users" ];
    };
    # A whitelist for it would bind every member of rpc.group.
    testCookieUser = {
      expr = failing { users = users [ "__cookie__" ]; };
      expected = [ "services.tender-stack.bitcoind.mainnet.rpc.users" ];
    };
    testPasswordFile = {
      expr = failing {
        users.probe = {
          passwordFile = "/run/secrets/probe";
          calls = [ "getblockcount" ];
        };
      };
      expected = [ ];
    };
    testBothPasswords = {
      expr = failing {
        users.probe = {
          passwordHMAC = "00$" + lib.strings.replicate 64 "0";
          passwordFile = "/run/secrets/probe";
          calls = [ "getblockcount" ];
        };
      };
      expected = [ "services.tender-stack.bitcoind.mainnet.rpc.users.probe" ];
    };
    testNoPassword = {
      expr = failing { users.probe.calls = [ "getblockcount" ]; };
      expected = [ "services.tender-stack.bitcoind.mainnet.rpc.users.probe" ];
    };
    testBindWithAllowFrom = {
      expr = failing {
        bind = [ "192.0.2.1" ];
        allowFrom = [ "192.0.2.2" ];
      };
      expected = [ ];
    };
    # Core would ignore the bind and stay on loopback.
    testBindAlone = {
      expr = failing { bind = [ "192.0.2.1" ]; };
      expected = [ "services.tender-stack.bitcoind.mainnet.rpc.bind" ];
    };
    testBindAddress = {
      expr = bindsWith {
        bind = [ "192.0.2.1" ];
        allowFrom = [ "192.0.2.2" ];
      };
      expected = {
        binds = [
          "-rpcbind=127.0.0.1"
          "-rpcbind=192.0.2.1"
          "-rpcbind=[::1]"
        ];
        waits = true;
      };
    };
    testBindWildcard = {
      expr = bindsWith {
        bind = [
          "192.0.2.1"
          "0.0.0.0"
        ];
        allowFrom = [ "192.0.2.2" ];
      };
      expected = {
        binds = [
          "-rpcbind=0.0.0.0"
          "-rpcbind=[::1]"
        ];
        waits = false;
      };
    };
    testBindLoopbackDedup = {
      expr = [
        (bindsWith {
          bind = [
            "127.0.0.1"
            "::1"
          ];
          allowFrom = [ "::1" ];
        })
        (bindsWith {
          bind = [
            "127.0.0.1"
            "0::1"
          ];
          allowFrom = [ "::1" ];
        })
      ];
      expected = lib.replicate 2 {
        binds = [
          "-rpcbind=127.0.0.1"
          "-rpcbind=[::1]"
        ];
        waits = false;
      };
    };
    testBindIpv6Address = {
      expr = bindsWith {
        bind = [ "2001:0db8::1" ];
        allowFrom = [ "2001:db8::/32" ];
      };
      expected = {
        binds = [
          "-rpcbind=127.0.0.1"
          "-rpcbind=[::1]"
          "-rpcbind=[2001:db8::1]"
        ];
        waits = true;
      };
    };
    testBindIpv6Wildcard = {
      expr = bindsWith {
        bind = [
          "::"
          "fd00::1"
        ];
        allowFrom = [ "::/0" ];
      };
      expected = {
        binds = [
          "-rpcbind=127.0.0.1"
          "-rpcbind=[::]"
        ];
        waits = false;
      };
    };
    testBindMixedWildcardAndExplicit = {
      expr = {
        v4WildV6Explicit = bindsWith {
          bind = [
            "0.0.0.0"
            "fd00::1"
          ];
          allowFrom = [
            "192.0.2.0/24"
            "fd00::/64"
          ];
        };
        v6WildV4Explicit = bindsWith {
          bind = [
            "::"
            "192.0.2.1"
          ];
          allowFrom = [
            "192.0.2.0/24"
            "fd00::/64"
          ];
        };
      };
      expected = {
        v4WildV6Explicit = {
          binds = [
            "-rpcbind=0.0.0.0"
            "-rpcbind=[::1]"
            "-rpcbind=[fd00::1]"
          ];
          waits = true;
        };
        v6WildV4Explicit = {
          binds = [
            "-rpcbind=127.0.0.1"
            "-rpcbind=192.0.2.1"
            "-rpcbind=[::]"
          ];
          waits = true;
        };
      };
    };
    testLinkLocalBindRejected = {
      expr = [
        (builtins.tryEval (
          let
            v =
              (configWith (
                network "regtest" {
                  rpc = {
                    bind = [ "fe80::1" ];
                    allowFrom = [ "fe80::/10" ];
                  };
                }
              )).services.tender-stack.bitcoind.regtest.rpc.bind;
          in
          builtins.deepSeq v v
        )).success
        (builtins.tryEval (
          let
            v =
              (configWith (
                network "regtest" {
                  rpc = {
                    bind = [ "::1" ];
                    allowFrom = [ "fe80::/10" ];
                  };
                }
              )).services.tender-stack.bitcoind.regtest.rpc.allowFrom;
          in
          builtins.deepSeq v v
        )).success
      ];
      expected = [
        false
        true
      ];
    };
    testIpv4MappedRejected = {
      expr = [
        (builtins.tryEval (
          let
            v =
              (configWith (
                network "regtest" {
                  rpc = {
                    bind = [ "::ffff:127.0.0.1" ];
                    allowFrom = [ "127.0.0.1" ];
                  };
                }
              )).services.tender-stack.bitcoind.regtest.rpc.bind;
          in
          builtins.deepSeq v v
        )).success
        (builtins.tryEval (
          let
            v =
              (configWith (
                network "regtest" {
                  rpc = {
                    bind = [ "192.0.2.1" ];
                    allowFrom = [ "::ffff:0:0/96" ];
                  };
                }
              )).services.tender-stack.bitcoind.regtest.rpc.allowFrom;
          in
          builtins.deepSeq v v
        )).success
      ];
      expected = [
        false
        false
      ];
    };
    testAllowFromAlone = {
      expr = failing { allowFrom = [ "192.0.2.2" ]; };
      expected = [ "services.tender-stack.bitcoind.mainnet.rpc.bind" ];
    };
    testWalletDefaultPackage = {
      expr = failingWith (network "regtest" { wallet = true; });
      expected = [ "services.tender-stack.bitcoind.regtest.wallet" ];
    };
    testWalletNixpkgs = {
      expr = failingWith (
        network "regtest" {
          wallet = true;
          package = pkgs.bitcoind;
        }
      );
      expected = [ ];
    };
    testWalletRebuiltDefaults = {
      expr = [
        (failingWith (
          network "mainnet" {
            wallet = true;
            package = (defaultPackage "mainnet").override { withWallet = true; };
          }
        ))
        (failingWith (
          network "mutinynet" {
            wallet = true;
            package = (defaultPackage "mutinynet").overrideAttrs (old: {
              cmakeFlags = lib.remove (lib.cmakeBool "ENABLE_WALLET" false) old.cmakeFlags;
            });
          }
        ))
      ];
      expected = [
        [ ]
        [ ]
      ];
    };
    testWalletKeepsWallet = {
      expr =
        map
          (
            package:
            disablesWallet "mainnet" {
              inherit package;
              wallet = true;
            }
          )
          [
            stock
            pkgs.bitcoind
          ];
      expected = [
        false
        false
      ];
    };
    testMutinynetDefault = {
      expr = failingWith (network "mutinynet" { });
      expected = [ ];
    };
    # Stock Core refuses -signetblocktime, so mutinynet would fail every start.
    testMutinynetStock = {
      expr = failingWith (network "mutinynet" { package = stock; });
      expected = [ "services.tender-stack.bitcoind.mutinynet.package" ];
    };
    testMutinynetNixpkgs = {
      expr = failingWith (network "mutinynet" { package = pkgs.bitcoind; });
      expected = [ "services.tender-stack.bitcoind.mutinynet.package" ];
    };
    testMutinynetDisabled = {
      expr = failingWith { services.tender-stack.bitcoind.mutinynet.package = stock; };
      expected = [ ];
    };
    testMutinynetCapable = {
      expr = failingWith (network "mutinynet" { package = withBlockTime; });
      expected = [ ];
    };
    testMainnetStock = {
      expr = failingWith (network "mainnet" { package = stock; });
      expected = [ ];
    };
    testRegtestStock = {
      expr = failingWith (network "regtest" { package = stock; });
      expected = [ ];
    };
    testTestnet4Stock = {
      expr = failingWith (network "testnet4" { package = stock; });
      expected = [ ];
    };
    testSignetStock = {
      expr = failingWith (network "signet" { package = stock; });
      expected = [ ];
    };
    testTestnet4AndSignetDefaults = {
      expr =
        let
          cfg = configWith {
            services.tender-stack.bitcoind = {
              testnet4.enable = true;
              signet.enable = true;
            };
          };
        in
        {
          testnet4Port = cfg.services.tender-stack.bitcoind.testnet4.rpc.port;
          signetPort = cfg.services.tender-stack.bitcoind.signet.rpc.port;
        };
      expected = {
        testnet4Port = 48332;
        signetPort = 58332;
      };
    };
    testP2pAssertions = {
      expr = {
        ifWithoutListen = failingWith (network "regtest" { p2p.firewall.interfaces = [ "eth1" ]; });
        bindWithoutListen = failingWith (network "regtest" { p2p.bind = [ "192.0.2.1" ]; });
        beyondLoopbackNoFirewall = failingWith (
          network "regtest" { p2p.listen = true; } // { networking.firewall.enable = false; }
        );
        unmanagedNoFirewall = failingWith (
          network "regtest" {
            p2p = {
              listen = true;
              firewall.managed = false;
            };
          }
          // {
            networking.firewall.enable = false;
          }
        );
        unmanagedWithInterfaces = failingWith (
          network "regtest" {
            p2p = {
              listen = true;
              firewall = {
                managed = false;
                interfaces = [ "eth1" ];
              };
            };
          }
        );
        loopbackNoFirewall = failingWith (
          network "regtest" {
            p2p = {
              listen = true;
              bind = [ "127.0.0.1" ];
            };
          }
          // {
            networking.firewall.enable = false;
          }
        );
        ifOnLoopback = failingWith (
          network "regtest" {
            p2p = {
              listen = true;
              bind = [ "127.0.0.1" ];
              firewall.interfaces = [ "eth1" ];
            };
          }
        );
        openedPort =
          (configWith (
            network "regtest" {
              p2p = {
                listen = true;
                firewall.interfaces = [ "eth1" ];
              };
            }
          )).networking.firewall.interfaces.eth1.allowedTCPPorts;
        customOpenedPort =
          (configWith (
            network "regtest" {
              p2p = {
                listen = true;
                port = 28444;
                firewall.interfaces = [ "eth1" ];
              };
            }
          )).networking.firewall.interfaces.eth1.allowedTCPPorts;
      };
      expected = {
        ifWithoutListen = [ "services.tender-stack.bitcoind.regtest.p2p.firewall.interfaces" ];
        bindWithoutListen = [ "services.tender-stack.bitcoind.regtest.p2p.bind" ];
        beyondLoopbackNoFirewall = [ "services.tender-stack.bitcoind.regtest.p2p.listen" ];
        unmanagedNoFirewall = [ ];
        unmanagedWithInterfaces = [ "services.tender-stack.bitcoind.regtest.p2p.firewall.interfaces" ];
        loopbackNoFirewall = [ ];
        ifOnLoopback = [ "services.tender-stack.bitcoind.regtest.p2p.firewall.interfaces" ];
        openedPort = [ 18444 ];
        customOpenedPort = [ 28444 ];
      };
    };
    testPruneAndDbCache = {
      expr =
        let
          admits =
            attr: v:
            (builtins.tryEval (
              let
                x =
                  (configWith (network "regtest" { ${attr} = v; })).services.tender-stack.bitcoind.regtest.${attr};
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          pruneWithTxindex = failingWith (
            network "regtest" {
              prune = 550;
              txindex = true;
            }
          );
          pruneAlone = failingWith (network "regtest" { prune = 550; });
          pruneValid = [
            (admits "prune" 549)
            (admits "prune" 550)
          ];
          dbCacheValid = [
            (admits "dbCache" 3)
            (admits "dbCache" 4)
            (admits "dbCache" 64)
            (admits "dbCache" 16384)
            (admits "dbCache" 16385)
          ];
        };
      expected = {
        pruneWithTxindex = [ "services.tender-stack.bitcoind.regtest.prune" ];
        pruneAlone = [ ];
        pruneValid = [
          false
          true
        ];
        dbCacheValid = [
          false
          true
          true
          true
          false
        ];
      };
    };
    testProxyTypes = {
      expr =
        let
          admits =
            v:
            (builtins.tryEval (
              let
                x = (configWith (network "regtest" { proxy = v; })).services.tender-stack.bitcoind.regtest.proxy;
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          valid = map admits [
            "127.0.0.1:9050"
            "[::1]:9050"
          ];
          invalid = map admits [
            "999.0.0.1:9050"
            "127.0.0.1:0"
            "127.0.0.1:65536"
            "[fe80::1]:9050"
            "[::ffff:127.0.0.1]:9050"
            "[::ffff:7f00:1]:9050"
            "localhost:9050"
          ];
        };
      expected = {
        valid = [
          true
          true
        ];
        invalid = lib.replicate 7 false;
      };
    };
    testExecStart = {
      expr =
        lib.hasPrefix "${stock}/bin/bitcoind "
          (configWith (network "regtest" { package = stock; }))
          .systemd.services.bitcoind-regtest.serviceConfig.ExecStart;
      expected = true;
    };
    testDefaultsNoWallet = {
      expr = map (name: disablesWallet name { }) [
        "mainnet"
        "regtest"
        "mutinynet"
        "testnet4"
        "signet"
      ];
      expected = [
        false
        false
        false
        false
        false
      ];
    };
    testStockWallet = {
      expr = map (package: disablesWallet "regtest" { inherit package; }) [
        stock
        withBlockTime
        pkgs.bitcoind
      ];
      expected = [
        true
        true
        true
      ];
    };
    testDefaultsRebuiltWithWallet = {
      expr = [
        (disablesWallet "mainnet" { package = (defaultPackage "mainnet").override { withWallet = true; }; })
        (disablesWallet "mutinynet" {
          package = (defaultPackage "mutinynet").overrideAttrs (old: {
            cmakeFlags = lib.remove (lib.cmakeBool "ENABLE_WALLET" false) old.cmakeFlags;
          });
        })
        (disablesWallet "mainnet" {
          package = (defaultPackage "mainnet").overrideAttrs (old: {
            cmakeFlags = old.cmakeFlags ++ [ "-DENABLE_WALLET=ON" ];
          });
        })
        (disablesWallet "mainnet" {
          package = (defaultPackage "mainnet").overrideAttrs (old: {
            cmakeFlags = old.cmakeFlags ++ [
              "-D"
              "ENABLE_WALLET=ON"
            ];
          });
        })
      ];
      expected = [
        true
        true
        true
        true
      ];
    };
  };
  awaitFor =
    bind: allowFrom:
    lib.removePrefix "+" (
      lib.findFirst (lib.hasInfix "await-binds") "" (
        lib.toList
          (configWith (
            network "regtest" {
              rpc = {
                inherit bind allowFrom;
              };
            }
          )).systemd.services.bitcoind-regtest.serviceConfig.ExecStartPre
      )
    );
  awaitBindsScript = awaitFor [ "fd00::1" ] [ "fd00::/64" ];
  awaitV4WildV6Explicit =
    awaitFor
      [
        "0.0.0.0"
        "fd00::1"
      ]
      [
        "192.0.2.0/24"
        "fd00::/64"
      ];
  awaitV6WildV4Explicit =
    awaitFor
      [
        "::"
        "192.0.2.1"
      ]
      [
        "192.0.2.0/24"
        "fd00::/64"
      ];
  testnet4Exec =
    (configWith (network "testnet4" { })).systemd.services.bitcoind-testnet4.serviceConfig.ExecStart;
  signetExec =
    (configWith (network "signet" { })).systemd.services.bitcoind-signet.serviceConfig.ExecStart;
  fullP2pUnit =
    (configWith (
      network "regtest" {
        dbCache = 64;
        prune = 550;
        proxy = "127.0.0.1:9050";
        p2p = {
          listen = true;
          bind = [
            "192.0.2.1"
            "fd00::1"
          ];
          firewall.interfaces = [ "eth1" ];
        };
      }
    )).systemd.services.bitcoind-regtest.serviceConfig;
  fullP2pAwait = lib.removePrefix "+" (
    lib.findFirst (lib.hasInfix "await-binds") "" (lib.toList fullP2pUnit.ExecStartPre)
  );
  customP2pPortExec =
    (configWith (
      network "regtest" {
        p2p = {
          listen = true;
          port = 28444;
        };
      }
    )).systemd.services.bitcoind-regtest.serviceConfig.ExecStart;
  proxyOnlyExec =
    (configWith (network "regtest" { proxy = "127.0.0.1:9050"; }))
    .systemd.services.bitcoind-regtest.serviceConfig.ExecStart;
  p2pWildcardUnit =
    (configWith (
      network "regtest" {
        p2p = {
          listen = true;
          bind = [
            "0.0.0.0"
            "192.0.2.1"
            "127.0.0.1"
            "::"
            "fd00::1"
          ];
        };
      }
    )).systemd.services.bitcoind-regtest.serviceConfig;
  p2pWildcardHasAwait = lib.any (lib.hasInfix "await-binds") (
    lib.toList (p2pWildcardUnit.ExecStartPre or [ ])
  );
  p2pMixedAndDedupeUnit =
    (configWith (
      network "regtest" {
        rpc = {
          bind = [
            "192.0.2.1"
            "2001:0db8::0001"
          ];
          allowFrom = [
            "192.0.2.0/24"
            "2001:db8::/32"
          ];
        };
        p2p = {
          listen = true;
          bind = [
            "127.0.0.1"
            "::1"
            "0::1"
            "192.0.2.1"
            "2001:db8::1"
            "2001:0db8::1"
            "fd00::1"
          ];
        };
      }
    )).systemd.services.bitcoind-regtest.serviceConfig;
  p2pMixedAwait = lib.removePrefix "+" (
    lib.findFirst (lib.hasInfix "await-binds") "" (lib.toList p2pMixedAndDedupeUnit.ExecStartPre)
  );
  p2pV4WildV6ExplicitUnit =
    (configWith (
      network "regtest" {
        p2p = {
          listen = true;
          bind = [
            "0.0.0.0"
            "192.0.2.1"
            "fd00::2"
          ];
        };
      }
    )).systemd.services.bitcoind-regtest.serviceConfig;
  p2pV4WildV6ExplicitAwait = lib.removePrefix "+" (
    lib.findFirst (lib.hasInfix "await-binds") "" (lib.toList p2pV4WildV6ExplicitUnit.ExecStartPre)
  );
in
pkgs.runCommand "bitcoind-assertions" { } (
  if wrong == [ ] then
    ''
      grep -qF -- '-o addr show to "$address" -tentative -dadfailed' ${awaitBindsScript}
      grep -qF 'addresses=(fd00::1)' ${awaitV4WildV6Explicit}
      if grep -qF '0.0.0.0' ${awaitV4WildV6Explicit}; then exit 1; fi
      grep -qF 'addresses=(192.0.2.1)' ${awaitV6WildV4Explicit}
      if grep -qF '::' ${awaitV6WildV4Explicit}; then exit 1; fi
      printf '%s\n' ${lib.escapeShellArg testnet4Exec} | grep -qE -- '(^|[[:space:]])-testnet4([[:space:]]|$)'
      printf '%s\n' ${lib.escapeShellArg testnet4Exec} | grep -qE -- '(^|[[:space:]])-rpcport=48332([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg signetExec} | grep -qE -- '(^|[[:space:]])-signet([[:space:]]|$)'
      printf '%s\n' ${lib.escapeShellArg signetExec} | grep -qE -- '(^|[[:space:]])-rpcport=58332([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qE -- '(^|[[:space:]])-port=18444([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qE -- '(^|[[:space:]])-dbcache=64([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qE -- '(^|[[:space:]])-prune=550([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qE -- '(^|[[:space:]])-listen=1([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qE -- '(^|[[:space:]])-natpmp=0([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qF -- '-bind=192.0.2.1'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qF -- '-bind=[fd00::1]'
      printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -qF -- '-proxy=127.0.0.1:9050'
      onion_count=$(printf '%s\n' ${lib.escapeShellArg fullP2pUnit.ExecStart} | grep -oE -- '-listenonion=0' | wc -l)
      [ "$onion_count" -eq 1 ]
      grep -qF 'addresses=(192.0.2.1 fd00::1)' ${fullP2pAwait}

      printf '%s\n' ${lib.escapeShellArg customP2pPortExec} | grep -qE -- '(^|[[:space:]])-port=28444([[:space:]\\]|$)'

      printf '%s\n' ${lib.escapeShellArg proxyOnlyExec} | grep -qE -- '(^|[[:space:]])-listen=0([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg proxyOnlyExec} | grep -qF -- '-proxy=127.0.0.1:9050'
      proxy_onion_count=$(printf '%s\n' ${lib.escapeShellArg proxyOnlyExec} | grep -oE -- '-listenonion=0' | wc -l)
      [ "$proxy_onion_count" -eq 1 ]
      if printf '%s\n' ${lib.escapeShellArg proxyOnlyExec} | grep -qF -- '-natpmp=0'; then exit 1; fi

      printf '%s\n' ${lib.escapeShellArg p2pWildcardUnit.ExecStart} | grep -qF -- '-bind=0.0.0.0'
      printf '%s\n' ${lib.escapeShellArg p2pWildcardUnit.ExecStart} | grep -qF -- '-bind=[::]'
      if printf '%s\n' ${lib.escapeShellArg p2pWildcardUnit.ExecStart} | grep -qF -- '-bind=192.0.2.1'; then exit 1; fi
      if printf '%s\n' ${lib.escapeShellArg p2pWildcardUnit.ExecStart} | grep -qF -- '-bind=127.0.0.1'; then exit 1; fi
      if printf '%s\n' ${lib.escapeShellArg p2pWildcardUnit.ExecStart} | grep -qF -- '-bind=[fd00::1]'; then exit 1; fi
      [ "${lib.boolToString p2pWildcardHasAwait}" = "false" ]

      printf '%s\n' ${lib.escapeShellArg p2pMixedAndDedupeUnit.ExecStart} | grep -qF -- '-bind=127.0.0.1'
      printf '%s\n' ${lib.escapeShellArg p2pMixedAndDedupeUnit.ExecStart} | grep -qF -- '-bind=192.0.2.1'
      printf '%s\n' ${lib.escapeShellArg p2pMixedAndDedupeUnit.ExecStart} | grep -qF -- '-bind=[fd00::1]'
      lo6_count=$(printf '%s\n' ${lib.escapeShellArg p2pMixedAndDedupeUnit.ExecStart} | grep -oF -- '-bind=[::1]' | wc -l)
      [ "$lo6_count" -eq 1 ]
      v6_dup_count=$(printf '%s\n' ${lib.escapeShellArg p2pMixedAndDedupeUnit.ExecStart} | grep -oF -- '-bind=[2001:db8::1]' | wc -l)
      [ "$v6_dup_count" -eq 1 ]
      grep -qF 'addresses=(192.0.2.1 2001:db8::1 fd00::1)' ${p2pMixedAwait}

      printf '%s\n' ${lib.escapeShellArg p2pV4WildV6ExplicitUnit.ExecStart} | grep -qF -- '-bind=0.0.0.0'
      printf '%s\n' ${lib.escapeShellArg p2pV4WildV6ExplicitUnit.ExecStart} | grep -qF -- '-bind=[fd00::2]'
      if printf '%s\n' ${lib.escapeShellArg p2pV4WildV6ExplicitUnit.ExecStart} | grep -qF -- '-bind=192.0.2.1'; then exit 1; fi
      grep -qF 'addresses=(fd00::2)' ${p2pV4WildV6ExplicitAwait}
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
