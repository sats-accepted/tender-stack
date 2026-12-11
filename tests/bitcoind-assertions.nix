# Spec 02: bitcoind, the module's assertions, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  # The option named first by each services.lsp.bitcoind assertion that fails, for these mainnet RPC settings.
  failing =
    rpc:
    let
      inherit
        (pkgs.nixos [
          module
          {
            services.lsp.bitcoind.mainnet = {
              enable = true;
              inherit rpc;
            };
            system.stateVersion = lib.trivial.release;
          }
        ])
        config
        ;
    in
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (a: !a.assertion && lib.hasPrefix "services.lsp.bitcoind." a.message) config.assertions
    );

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
  };
in
pkgs.runCommand "bitcoind-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
