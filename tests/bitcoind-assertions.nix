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
    testAllowFromAlone = {
      expr = failing { allowFrom = [ "192.0.2.2" ]; };
      expected = [ "services.lsp.bitcoind.mainnet.rpc.bind" ];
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
  };
in
pkgs.runCommand "bitcoind-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
