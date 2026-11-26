# Spec 02: bitcoind, the module's assertions, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  # The option named first by each services.lsp.bitcoind assertion that fails, for these RPC users.
  failing =
    users:
    let
      inherit
        (pkgs.nixos [
          module
          {
            services.lsp.bitcoind.mainnet = {
              enable = true;
              rpc.users = lib.genAttrs users (_: {
                passwordHMAC = "00$" + lib.strings.replicate 64 "0";
                calls = [ "getblockcount" ];
              });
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

  wrong = lib.runTests {
    testPlainName = {
      expr = failing [ "ldk_server-1" ];
      expected = [ ];
    };
    # rpcauth splits on every colon, so Core would refuse to start.
    testColon = {
      expr = failing [ "a:b" ];
      expected = [ "services.lsp.bitcoind.mainnet.rpc.users" ];
    };
    # A whitelist for it would bind every member of rpc.group.
    testCookieUser = {
      expr = failing [ "__cookie__" ];
      expected = [ "services.lsp.bitcoind.mainnet.rpc.users" ];
    };
  };
in
pkgs.runCommand "bitcoind-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
