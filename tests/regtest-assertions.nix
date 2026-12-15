# Spec 07: the regtest profile's assertions and the settings it fixes, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  configWith =
    settings:
    (pkgs.nixos [
      module
      { services.lsp.regtest.enable = true; }
      settings
      { system.stateVersion = lib.trivial.release; }
    ]).config;

  # The option named first by each services.lsp.regtest assertion that fails.
  failingWith =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (a: !a.assertion && lib.hasPrefix "services.lsp.regtest" a.message)
        (configWith settings).assertions
    );

  defaults = configWith { };
  open.services.lsp.regtest = {
    firewall.interfaces = [ "eth1" ];
    rpcAllowFrom = [ "192.0.2.2" ];
  };
  services = defaults.services.lsp;
  bitcoind = services.bitcoind.regtest;
  inherit (services.ldk-server.regtest) lsps2;

  wrong = lib.runTests {
    testDefaults = {
      expr = failingWith { };
      expected = [ ];
    };
    testBesideMutinynet = {
      expr = failingWith { services.lsp.bitcoind.mutinynet.enable = true; };
      expected = [ "services.lsp.regtest" ];
    };
    testBesideMainnet = {
      expr = failingWith { services.lsp.bitcoind.mainnet.enable = true; };
      expected = [ "services.lsp.regtest" ];
    };
    testInterfacesAlone = {
      expr = failingWith { services.lsp.regtest.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.regtest.firewall.interfaces" ];
    };
    testAllowFromAlone = {
      expr = failingWith { services.lsp.regtest.rpcAllowFrom = [ "192.0.2.2" ]; };
      expected = [ "services.lsp.regtest.firewall.interfaces" ];
    };
    testOpen = {
      expr = failingWith open;
      expected = [ ];
    };
    testOpenPorts = {
      expr = lib.sort lib.lessThan (configWith open).networking.firewall.interfaces.eth1.allowedTCPPorts;
      expected = [
        3002
        8080
        13537
        18011
        18443
        19735
        23537
        29735
      ];
    };
    testClosedByDefault = {
      expr = {
        inherit (defaults.networking.firewall) interfaces;
        inherit (bitcoind.rpc) bind;
      };
      expected = {
        interfaces = { };
        bind = [ ];
      };
    };
    # Spec 05's schedule, with its splice defaults.
    testStagingTerms = {
      expr = {
        inherit (lsps2)
          enable
          openingFeePpm
          minOpeningFeeMsat
          minPaymentSizeMsat
          maxPaymentSizeMsat
          overProvisioningPpm
          minChannelLifetime
          maxClientToSelfDelay
          clientTrustsLsp
          disableClientReserve
          inboundSpliceMinDepth
          outboundSpliceMinDepth
          spliceFallback
          ;
      };
      expected = {
        enable = true;
        openingFeePpm = 10000;
        minOpeningFeeMsat = 0;
        minPaymentSizeMsat = 1010102;
        maxPaymentSizeMsat = 250000000;
        overProvisioningPpm = 1000000;
        minChannelLifetime = 4320;
        maxClientToSelfDelay = 1440;
        clientTrustsLsp = false;
        disableClientReserve = true;
        inboundSpliceMinDepth = 1;
        outboundSpliceMinDepth = 0;
        spliceFallback = "fail_payment";
      };
    };
    testWallet = {
      expr = [
        bitcoind.wallet
        (bitcoind.package == pkgs.bitcoind)
      ];
      expected = [
        true
        true
      ];
    };
    testLoopbackByDefault = {
      expr = map (s: s.bindAddress) [
        services.esplora.regtest
        services.ldk-server.regtest
        services.rgs.regtest
        services.vss-server
      ];
      expected = lib.replicate 4 "127.0.0.1";
    };
  };
in
pkgs.runCommand "regtest-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
