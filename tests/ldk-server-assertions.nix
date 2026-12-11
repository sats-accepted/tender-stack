# Spec 05: the LSP's node, the module's assertions and option types, evaluated without a VM.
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
    testPasswordFileTypes = {
      expr = map admitted [
        "/run/secrets/ldk-server-regtest-rpc-password"
        "/nix/store/00000000000000000000000000000000-password"
        "run/secrets/password"
      ];
      expected = [
        true
        false
        false
      ];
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
  };
in
pkgs.runCommand "ldk-server-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
