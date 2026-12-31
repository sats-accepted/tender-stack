# Spec: specs/architecture.md: the regtest profile's assertions and the settings it fixes, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  configWith =
    settings:
    (evalNixos [
      module
      { services.tender-stack.regtest.enable = true; }
      settings
      { system.stateVersion = lib.trivial.release; }
    ]).config;

  # The option named first by each services.tender-stack.regtest assertion that fails.
  failingWith =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.regtest" a.message
      ) (configWith settings).assertions
    );

  defaults = configWith { };
  otherNetworks.services.tender-stack.bitcoind = {
    mainnet.enable = true;
    mutinynet.enable = true;
  };
  hostVss.services.tender-stack.vss-server.mainnet = {
    enable = true;
    acknowledgeNoBackup = true;
    bindAddress = "192.0.2.7";
    firewall.interfaces = [ "wan0" ];
  };
  open.services.tender-stack.regtest = {
    firewall.interfaces = [ "eth1" ];
    rpcAllowFrom = [ "192.0.2.2" ];
  };
  services = defaults.services.tender-stack;
  bitcoind = services.bitcoind.regtest;
  inherit (services.ldk-server.regtest) lsps2;

  wrong = lib.runTests {
    testDefaults = {
      expr = failingWith { };
      expected = [ ];
    };
    testBesideOtherNetworks = {
      expr =
        let
          config = configWith otherNetworks;
          unit = name: config.services.bitcoind.${name}.extraCmdlineOptions;
        in
        {
          failing = failingWith otherNetworks;
          users = map (name: config.services.tender-stack.bitcoind.${name}.rpc.users) [
            "mainnet"
            "mutinynet"
          ];
          fallbackFee = map (name: lib.any (lib.hasPrefix "-fallbackfee") (unit name)) [
            "mainnet"
            "mutinynet"
          ];
          wallet = map (name: config.services.tender-stack.bitcoind.${name}.wallet) [
            "mainnet"
            "mutinynet"
          ];
        };
      expected = {
        failing = [ ];
        users = [
          { }
          { }
        ];
        fallbackFee = [
          false
          false
        ];
        wallet = [
          false
          false
        ];
      };
    };
    testEnablesRegtestVss = {
      expr = lib.mapAttrs (_: c: c.enable) services.vss-server;
      expected = {
        mainnet = false;
        regtest = true;
        mutinynet = false;
        testnet4 = false;
        signet = false;
      };
    };
    testBesideHostVss = {
      expr =
        map
          (
            regtest:
            let
              settings = lib.recursiveUpdate regtest hostVss;
              config = configWith settings;
              export = config.systemd.services.regtest-export;
            in
            {
              failing = failingWith settings;
              inherit (config.services.tender-stack.vss-server.mainnet) bindAddress;
              vssInterfaces = config.services.tender-stack.vss-server.mainnet.firewall.interfaces;
              waits =
                lib.elem "vss-server-regtest.service" export.after
                && lib.hasInfix "127.0.0.1:18080/metrics" export.script;
            }
          )
          [
            { }
            open
          ];
      expected = lib.replicate 2 {
        failing = [ ];
        bindAddress = "192.0.2.7";
        vssInterfaces = [ "wan0" ];
        waits = true;
      };
    };
    testExportWaitsForRegtestVss = {
      expr =
        let
          export = defaults.systemd.services.regtest-export;
        in
        lib.elem "vss-server-regtest.service" export.after
        && lib.hasInfix "127.0.0.1:18080/metrics" export.script;
      expected = true;
    };
    testExportMapsIpv6Wildcard = {
      expr =
        let
          cfg = configWith {
            networking.firewall.enable = false;
            services.tender-stack = {
              vss-server.regtest = {
                bindAddress = lib.mkForce "::";
                firewall.managed = lib.mkForce false;
              };
              esplora.regtest = {
                bindAddress = lib.mkForce "::";
                firewall.managed = lib.mkForce false;
              };
              rgs.regtest = {
                bindAddress = lib.mkForce "::";
                firewall.managed = lib.mkForce false;
              };
            };
          };
          inherit (cfg.systemd.services.regtest-export) script;
        in
        lib.hasInfix "http://[::1]:18080/metrics" script
        && lib.hasInfix "http://[::1]:3002/blocks/tip/height" script
        && lib.hasInfix "http://[::1]:18011/" script;
      expected = true;
    };
    testInterfacesAlone = {
      expr = failingWith { services.tender-stack.regtest.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.tender-stack.regtest.firewall.interfaces" ];
    };
    testAllowFromAlone = {
      expr = failingWith { services.tender-stack.regtest.rpcAllowFrom = [ "192.0.2.2" ]; };
      expected = [ "services.tender-stack.regtest.firewall.interfaces" ];
    };
    testOpen = {
      expr = failingWith open;
      expected = [ ];
    };
    testOpenPorts = {
      expr = lib.sort lib.lessThan (configWith open).networking.firewall.interfaces.eth1.allowedTCPPorts;
      expected = [
        3002
        13537
        18011
        18080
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
    # LSPS2 schedule (specs/ldk-server-fork.md), with its splice defaults.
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
          existingClientBuys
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
        existingClientBuys = "splice_or_fail";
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
        services.vss-server.regtest
      ];
      expected = lib.replicate 4 "127.0.0.1";
    };
    testRgsHttpDisabledFails = {
      expr = map (a: a.message) (
        lib.filter (a: !a.assertion && lib.hasPrefix "services.tender-stack.regtest" a.message)
          (configWith { services.tender-stack.rgs.regtest.http.enable = false; }).assertions
      );
      expected = [
        "services.tender-stack.regtest requires services.tender-stack.rgs.regtest.http.enable to be true: regtest-export waits on rgs-regtest-http.service."
      ];
    };
  };
in
pkgs.runCommand "regtest-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
