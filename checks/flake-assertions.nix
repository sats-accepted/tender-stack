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

  resolverMasked =
    (pkgs.nixos [
      self.nixosModules.default
      {
        services = {
          lsp = {
            vss-server.mutinynet = {
              enable = true;
              backup = {
                enable = true;
                directory = "/mnt/backup/vss-mutinynet";
              };
            };
            rgs.mutinynet = {
              enable = true;
              backup = {
                enable = true;
                directory = "/mnt/backup/rgs-mutinynet";
              };
            };
            esplora.mutinynet.enable = true;
            fulcrum.mutinynet.enable = true;
            regtest.enable = true;
          };
          nscd.enableNsncd = false;
          resolved.enable = true;
        };
        system.stateVersion = lib.trivial.release;
      }
    ]).config;

  enabledFlags =
    cfg:
    let
      lsp = cfg.services.lsp;
      perNetwork = service: lib.mapAttrsToList (_: net: net.enable) lsp.${service};
    in
    [
      lsp.regtest.enable
    ]
    ++ perNetwork "bitcoind"
    ++ perNetwork "esplora"
    ++ perNetwork "fulcrum"
    ++ perNetwork "ldk-server"
    ++ perNetwork "rgs"
    ++ perNetwork "vss-server";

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
    testDefaultLeavesHostResolverUntouched = {
      expr = {
        mask = combined.config.services.lsp.internal.maskLocalResolvers;
        tmpfiles = lib.any (
          r: lib.hasInfix "/run/nscd" r || lib.hasInfix "/run/systemd/resolve" r || lib.hasInfix "/run/dbus" r
        ) combined.config.systemd.tmpfiles.rules;
        hasPreserve = combined.config.systemd.services.nscd.serviceConfig ? RuntimeDirectoryPreserve;
        hasPre = combined.config.systemd.services.nscd.serviceConfig ? ExecStartPre;
      };
      expected = {
        mask = false;
        tmpfiles = false;
        hasPreserve = false;
        hasPre = false;
      };
    };
    testResolverMaskingScoped = {
      expr =
        let
          svcs = resolverMasked.systemd.services;
          maskedUnits = [
            "vss-server-mutinynet"
            "vss-mutinynet-postgresql"
            "vss-mutinynet-postgresql-backup"
            "vss-mutinynet-postgresql-backup-check"
            "vss-server-regtest"
            "vss-regtest-postgresql"
            "rgs-mutinynet-postgresql"
            "rgs-mutinynet-postgresql-backup"
            "rgs-mutinynet-postgresql-backup-check"
            "rgs-mutinynet-http"
          ];
          unmaskedUnits = [
            "bitcoind-mutinynet"
            "esplora-mutinynet"
            "fulcrum-mutinynet"
            "rgs-mutinynet"
            "rgs-mutinynet-freshness-check"
            "ldk-server-regtest"
            "regtest-payer"
            "regtest-lsp-grpc"
            "regtest-payer-grpc"
            "regtest-export"
          ];
          expectedPaths = [
            "/run/nscd"
            "/run/systemd/resolve"
            "/run/dbus"
          ];
          nscdPre = svcs.nscd.serviceConfig.ExecStartPre;
        in
        {
          mask = resolverMasked.services.lsp.internal.maskLocalResolvers;
          rules = lib.all (r: lib.elem r resolverMasked.systemd.tmpfiles.rules) [
            "d /run/nscd :0755 :nscd :nscd -"
            "d /run/systemd/resolve :0755 :systemd-resolve :systemd-resolve -"
            "d /run/dbus :0755 :root :root -"
          ];
          preserve = svcs.nscd.serviceConfig.RuntimeDirectoryPreserve;
          nscdPre = lib.any (
            cmd: lib.hasInfix "HOME=/var/empty" cmd && lib.hasInfix "rm -f /run/nscd/nscd.pid" cmd
          ) nscdPre;
          masked = lib.all (u: svcs.${u}.serviceConfig.InaccessiblePaths == expectedPaths) maskedUnits;
          unmasked = lib.all (u: !(svcs.${u}.serviceConfig ? InaccessiblePaths)) unmaskedUnits;
          grpcFamilies = map (u: svcs.${u}.serviceConfig.RestrictAddressFamilies) [
            "regtest-lsp-grpc"
            "regtest-payer-grpc"
          ];
        };
      expected = {
        mask = true;
        rules = true;
        preserve = true;
        nscdPre = true;
        masked = true;
        unmasked = true;
        grpcFamilies = [
          [
            "AF_INET"
            "AF_INET6"
          ]
          [
            "AF_INET"
            "AF_INET6"
          ]
        ];
      };
    };
  };
in
pkgs.runCommand "flake-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
