# Spec: specs/deployment-and-bootstrap.md: what lsp status's manifest lists, evaluated without a VM, and that the built command reads it.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  configWith =
    settings:
    (evalNixos [
      module
      settings
      { system.stateVersion = lib.trivial.release; }
    ]).config;

  lspPackages = config: lib.filter (p: lib.getName p == "lsp") config.environment.systemPackages;
  manifestFile = config: config.environment.etc."lsp/status.json".source;
  parsed = config: builtins.fromJSON (builtins.unsafeDiscardStringContext (manifestFile config).text);
  manifestOf = settings: parsed (configWith settings);

  backup = directory: {
    enable = true;
    inherit directory;
  };

  everythingConfig = configWith {
    services.lsp = {
      status.enable = true;
      fulcrum.mutinynet.enable = true;
      esplora.mutinynet = {
        enable = true;
        bindAddress = "0.0.0.0";
        firewall.managed = false;
      };
      vss-server.mutinynet = {
        enable = true;
        maxRequestBodySize = 4 * 1024 * 1024;
        backup = backup "/mnt/backup/vss";
      };
      rgs.mutinynet = {
        enable = true;
        backup = backup "/mnt/backup/rgs";
      };
      ldk-server.mutinynet.enable = true;
      proxy = {
        enable = true;
        acme.enable = false;
        vss.mutinynet = {
          enable = true;
          domain = "vss.example.test";
          sslCertificate = "/etc/ssl/certs/vss.crt";
          sslCertificateKey = "/run/secrets/vss.key";
        };
      };
    };
  };

  everything = parsed everythingConfig;

  bare = manifestOf {
    services.lsp = {
      status.enable = true;
      rgs.mutinynet = {
        enable = true;
        http.enable = false;
      };
      vss-server.mutinynet.enable = true;
    };
  };

  services = map (lib.removeSuffix ".service");
  pairs =
    names:
    map (n: {
      service = "${n}.service";
      timer = "${n}.timer";
    }) names;

  wrong = lib.runTests {
    testEveryDaemon = {
      expr = services (map (d: d.unit) everything.daemons);
      expected = [
        "bitcoind-mutinynet"
        "esplora-mutinynet"
        "fulcrum-mutinynet"
        "vss-server-mutinynet"
        "vss-mutinynet-postgresql"
        "rgs-mutinynet"
        "rgs-mutinynet-postgresql"
        "rgs-mutinynet-http"
        "ldk-server-mutinynet"
        "nginx"
      ];
    };
    testEveryPair = {
      expr = everything.checks;
      expected = pairs [
        "vss-mutinynet-postgresql-backup"
        "vss-mutinynet-postgresql-backup-check"
        "rgs-mutinynet-postgresql-backup"
        "rgs-mutinynet-postgresql-backup-check"
        "rgs-mutinynet-freshness-check"
      ];
    };
    testOptionalUnitsLeftOut = {
      expr = {
        daemons = services (map (d: d.unit) bare.daemons);
        inherit (bare) checks;
        backup = (lib.findFirst (d: d.kind or null == "vss-server") null bare.daemons).pgbackrest;
      };
      expected = {
        daemons = [
          "bitcoind-mutinynet"
          "vss-server-mutinynet"
          "vss-mutinynet-postgresql"
          "rgs-mutinynet"
          "rgs-mutinynet-postgresql"
        ];
        checks = pairs [ "rgs-mutinynet-freshness-check" ];
        backup = null;
      };
    };
    testWhatItAsks = {
      expr = lib.listToAttrs (
        lib.concatMap (
          d:
          map (key: lib.nameValuePair "${d.kind}.${key}" d.${key}) (
            lib.intersectLists [ "cli" "url" "pgbackrest" "update_time" ] (lib.attrNames d)
          )
        ) (lib.filter (d: d ? kind) everything.daemons)
      );
      expected = {
        "bitcoind.cli" = "/run/current-system/sw/bin/bitcoin-cli-mutinynet";
        "esplora.url" = "http://127.0.0.1:${toString (configWith { }).services.lsp.esplora.mutinynet.port}";
        "vss-server.pgbackrest" = "/run/current-system/sw/bin/pgbackrest-vss-mutinynet-postgresql";
        "rgs.update_time" = "/var/lib/rgs-mutinynet/symlinks/update_time.txt";
        "ldk-server.cli" = "/run/current-system/sw/bin/ldk-server-cli-mutinynet";
      };
    };
    testOffByDefault = {
      expr =
        let
          config = configWith { };
        in
        {
          manifest = config.environment.etc ? "lsp/status.json";
          packages = lspPackages config;
        };
      expected = {
        manifest = false;
        packages = [ ];
      };
    };
    testInstallsLsp = {
      expr = lib.length (lspPackages everythingConfig);
      expected = 1;
    };
    testProfileEnables = {
      expr =
        (configWith {
          services.lsp.profiles.walletBackend = {
            enable = true;
            network = "mutinynet";
          };
        }).services.lsp.status.enable;
      expected = true;
    };
  };
in
if wrong != [ ] then
  throw "status assertions: ${lib.generators.toPretty { } wrong}"
else
  # No systemd runs here, so every unit is unhealthy: the report still lists each one.
  pkgs.runCommand "status-assertions" { nativeBuildInputs = [ pkgs.jq ]; } ''
    ${lib.getExe (lib.head (lspPackages everythingConfig))} status --json \
      --manifest ${manifestFile everythingConfig} > out
    jq -r '.units[].unit' out > units
    printf '%s\n' ${lib.escapeShellArgs (map (d: d.unit) everything.daemons)} | diff -u - units
    touch $out
  ''
