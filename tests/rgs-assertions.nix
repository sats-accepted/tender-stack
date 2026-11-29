# Spec 04: RGS, the module's assertions and regtest's missing peers, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  nixos =
    settings:
    pkgs.nixos [
      module
      { system.stateVersion = lib.trivial.release; }
      settings
    ];

  evaluate = settings: (nixos settings).config;

  # The option named first by each services.lsp.rgs assertion that fails, mutinynet enabled.
  failing =
    settings:
    let
      config = evaluate {
        imports = [ settings ];
        services.lsp.rgs.mutinynet.enable = true;
      };
    in
    # Conditions first: other modules' messages may not evaluate while their assertions hold.
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (a: !a.assertion && lib.hasPrefix "services.lsp.rgs." a.message) config.assertions
    );

  wrong = lib.runTests {
    testLoopbackWithoutFirewall = {
      expr = failing {
        services.lsp.rgs.mutinynet.bindAddress = "127.0.0.2";
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testBeyondLoopbackWithFirewall = {
      expr = failing { services.lsp.rgs.mutinynet.bindAddress = "0.0.0.0"; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.lsp.rgs.mutinynet.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.lsp.rgs.mutinynet.bindAddress" ];
    };
    testBeyondLoopbackWithFirewalldAlone = {
      expr = failing {
        services.lsp.rgs.mutinynet.bindAddress = "0.0.0.0";
        networking.firewall.enable = false;
        services.firewalld.enable = true;
      };
      expected = [ "services.lsp.rgs.mutinynet.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.lsp.rgs.mutinynet.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.rgs.mutinynet.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.lsp.rgs.mutinynet = {
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ ];
    };
    testEachNetworkItsOwn = {
      expr = failing {
        services.lsp.rgs.regtest = {
          enable = true;
          peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ "services.lsp.rgs.regtest.firewall.interfaces" ];
    };
    testRegtestNeedsPeers = {
      expr =
        let
          inherit ((nixos { services.lsp.rgs.regtest.enable = true; }).options.services.lsp.rgs)
            regtest
            mainnet
            ;
        in
        {
          regtest = regtest.peers.isDefined;
          mainnet = mainnet.peers.isDefined;
        };
      expected = {
        regtest = false;
        mainnet = true;
      };
    };
  };
in
pkgs.runCommand "rgs-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
