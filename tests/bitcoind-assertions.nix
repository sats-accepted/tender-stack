# Spec 02: bitcoind, the module's assertions, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  configWith =
    settings:
    (pkgs.nixos [
      module
      settings
      { system.stateVersion = lib.trivial.release; }
    ]).config;

  # The option named first by each services.lsp.bitcoind assertion that fails.
  failingWith =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.lsp.bitcoind." a.message
      ) (configWith settings).assertions
    );

  # The same, for these mainnet RPC settings.
  failing =
    rpc:
    failingWith {
      services.lsp.bitcoind.mainnet = {
        enable = true;
        inherit rpc;
      };
    };

  # Stands for any build that declares no capability, as upstream's.
  stock = pkgs.writeShellScriptBin "bitcoind" "";
  withBlockTime = stock.overrideAttrs { passthru.lsp.signetBlockTime = true; };

  network = name: settings: {
    services.lsp.bitcoind.${name} = {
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
  defaultPackage = name: (configWith { }).services.lsp.bitcoind.${name}.package;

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
      expected = [ "services.lsp.bitcoind.mainnet.rpc.users" ];
    };
    # A whitelist for it would bind every member of rpc.group.
    testCookieUser = {
      expr = failing { users = users [ "__cookie__" ]; };
      expected = [ "services.lsp.bitcoind.mainnet.rpc.users" ];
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
      expected = [ "services.lsp.bitcoind.mainnet.rpc.users.probe" ];
    };
    testNoPassword = {
      expr = failing { users.probe.calls = [ "getblockcount" ]; };
      expected = [ "services.lsp.bitcoind.mainnet.rpc.users.probe" ];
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
      expected = [ "services.lsp.bitcoind.mainnet.rpc.bind" ];
    };
    testBindAddress = {
      expr = bindsWith {
        bind = [ "192.0.2.1" ];
        allowFrom = [ "192.0.2.2" ];
      };
      expected = {
        binds = [
          "-rpcbind=127.0.0.1"
          "-rpcbind=[::1]"
          "-rpcbind=192.0.2.1"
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
          "-rpcbind=[::1]"
          "-rpcbind=0.0.0.0"
        ];
        waits = false;
      };
    };
    testAllowFromAlone = {
      expr = failing { allowFrom = [ "192.0.2.2" ]; };
      expected = [ "services.lsp.bitcoind.mainnet.rpc.bind" ];
    };
    testWalletDefaultPackage = {
      expr = failingWith (network "regtest" { wallet = true; });
      expected = [ "services.lsp.bitcoind.regtest.wallet" ];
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
      expected = [ "services.lsp.bitcoind.mutinynet.package" ];
    };
    testMutinynetNixpkgs = {
      expr = failingWith (network "mutinynet" { package = pkgs.bitcoind; });
      expected = [ "services.lsp.bitcoind.mutinynet.package" ];
    };
    testMutinynetDisabled = {
      expr = failingWith { services.lsp.bitcoind.mutinynet.package = stock; };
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
      ];
      expected = [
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
in
pkgs.runCommand "bitcoind-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
