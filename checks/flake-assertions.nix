{ self, pkgs }:
let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;

  servicePackages = [
    "bitcoind"
    "bitcoind-mutinynet"
    "blockstream-electrs"
    "fulcrum"
    "ldk-server"
    "ldk-server-upstream"
    "rapid-gossip-sync-server"
    "vss-server"
  ];

  combined = pkgs.nixos [
    self.nixosModules.default
    self.nixosModules.bitcoind
    self.nixosModules.esplora
    self.nixosModules.fulcrum
    self.nixosModules.ldk-server
    self.nixosModules.rgs
    self.nixosModules.regtest
    self.nixosModules.vss-server
    { system.stateVersion = lib.trivial.release; }
  ];

  markerFulcrum = pkgs.runCommand "marker-fulcrum" { } "mkdir -p $out/bin";

  customPkgs =
    bitcoindVersion:
    pkgs.extend (
      _final: prev: {
        fulcrum = markerFulcrum;
        bitcoind = prev.bitcoind.overrideAttrs {
          version = bitcoindVersion;
          __intentionallyOverridingVersion = true;
        };
      }
    );

  evalWith =
    bitcoindVersion: locked:
    ((customPkgs bitcoindVersion).nixos [
      self.nixosModules.default
      {
        services.lsp.useVersionLockedPkgs = locked;
        system.stateVersion = lib.trivial.release;
      }
    ]).config;

  overlaid = pkgs.extend self.overlays.default;
  overlaidWithSwap = pkgs.extend (
    lib.composeManyExtensions [
      self.overlays.default
      (final: _prev: { bitcoind = final.lsp.bitcoind-mutinynet; })
    ]
  );

  enabledFlags =
    cfg:
    let
      lsp = cfg.services.lsp;
      perNetwork = service: lib.mapAttrsToList (_: net: net.enable) lsp.${service};
    in
    [
      lsp.vss-server.enable
      lsp.regtest.enable
    ]
    ++ perNetwork "bitcoind"
    ++ perNetwork "esplora"
    ++ perNetwork "fulcrum"
    ++ perNetwork "ldk-server"
    ++ perNetwork "rgs";

  wrong = lib.runTests {
    testCombinedOptionsExist = {
      expr = lib.all (name: combined.options.services.lsp ? ${name}) [
        "bitcoind"
        "esplora"
        "fulcrum"
        "ldk-server"
        "rgs"
        "regtest"
        "vss-server"
        "useVersionLockedPkgs"
      ];
      expected = true;
    };
    testDefaultEnablesNothing = {
      expr = lib.any lib.id (enabledFlags combined.config);
      expected = false;
    };
    testLockedDefault = {
      expr =
        let
          cfg = evalWith "99.0" true;
        in
        {
          fulcrum = cfg.services.lsp.fulcrum.mainnet.package.drvPath;
          mutinynet = cfg.services.lsp.bitcoind.mutinynet.package.drvPath;
        };
      expected = {
        fulcrum = self.packages.${system}.fulcrum.drvPath;
        mutinynet = self.packages.${system}.bitcoind-mutinynet.drvPath;
      };
    };
    testUnlockedFulcrumLazy = {
      expr = (evalWith "99.0" false).services.lsp.fulcrum.mainnet.package.drvPath;
      expected = markerFulcrum.drvPath;
    };
    testUnlockedMutinynetFailsAt99 = {
      expr =
        (builtins.tryEval (evalWith "99.0" false).services.lsp.bitcoind.mutinynet.package.drvPath).success;
      expected = false;
    };
    testUnlockedMutinynetControlAt32_1 = {
      expr =
        (builtins.tryEval (evalWith "32.1" false).services.lsp.bitcoind.mutinynet.package.drvPath).success;
      expected = true;
    };
    testUnlockedEsploraStaysPinned = {
      expr = (evalWith "99.0" false).services.lsp.esplora.mainnet.package.drvPath;
      expected = self.packages.${system}.blockstream-electrs.drvPath;
    };
    testOverlayExportsAll = {
      expr = lib.all (
        name:
        overlaid.lsp ? ${name}
        && lib.isDerivation overlaid.lsp.${name}
        && builtins.isString overlaid.lsp.${name}.drvPath
      ) servicePackages;
      expected = true;
    };
    testOverlayDoesNotShadow = {
      expr = {
        bitcoind = overlaid.bitcoind.drvPath;
        fulcrum = overlaid.fulcrum.drvPath;
      };
      expected = {
        bitcoind = pkgs.bitcoind.drvPath;
        fulcrum = pkgs.fulcrum.drvPath;
      };
    };
    testOverlaySwapNoRecursion = {
      expr =
        builtins.isString overlaidWithSwap.bitcoind.drvPath
        && overlaidWithSwap.bitcoind.drvPath == overlaidWithSwap.lsp.bitcoind-mutinynet.drvPath;
      expected = true;
    };
    testAarch64LinuxEval = {
      expr = lib.all (
        name: builtins.isString self.packages.aarch64-linux.${name}.drvPath
      ) servicePackages;
      expected = true;
    };
  };
in
pkgs.runCommand "flake-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
