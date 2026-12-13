# Spec 01: VSS, the module's assertions and its package's place in the unit, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  configWith =
    settings:
    (pkgs.nixos [
      module
      {
        services.lsp.vss-server.enable = true;
        system.stateVersion = lib.trivial.release;
      }
      settings
    ]).config;

  # The option named first by each assertion of this module's that fails.
  # Conditions first: other modules' messages may not evaluate while their assertions hold.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a:
        !a.assertion
        && (
          lib.hasPrefix "services.lsp.vss-server." a.message
          || lib.hasPrefix "systemd.services.vss-server." a.message
          || lib.hasPrefix "systemd.globalEnvironment " a.message
          || lib.hasPrefix "systemd.settings.Manager." a.message
        )
      ) (configWith settings).assertions
    );

  # Named unlike its binary, so getExe would point at bin/vss-server-stand-in; no passthru.lsp.
  stand-in =
    pkgs.runCommand "vss-server-stand-in" { }
      "mkdir -p $out/bin && touch $out/bin/vss-server";
  signing = stand-in.overrideAttrs { passthru.lsp.signatureAuth = true; };

  backupIn = directory: {
    services.lsp.vss-server.backup = {
      enable = true;
      inherit directory;
    };
  };

  # Whether the directory's type admits it.
  admitted =
    directory:
    let
      inherit
        (pkgs.nixos [
          module
          { system.stateVersion = lib.trivial.release; }
          (backupIn directory)
        ])
        config
        ;
    in
    (builtins.tryEval config.services.lsp.vss-server.backup.directory).success;

  wrong = lib.runTests {
    testExecStart = {
      expr =
        (configWith { services.lsp.vss-server.package = signing; })
        .systemd.services.vss-server.serviceConfig.ExecStart;
      expected = "${signing}/bin/vss-server";
    };
    testUndeclaredPackage = {
      expr = failing { services.lsp.vss-server.package = stand-in; };
      expected = [ "services.lsp.vss-server.package" ];
    };
    testDeclaredPackage = {
      expr = failing { services.lsp.vss-server.package = signing; };
      expected = [ ];
    };
    testJwtKey = {
      expr = map failing [
        { systemd.services.vss-server.environment.VSS_JWT_RSA_PEM = "key"; }
        { systemd.globalEnvironment.VSS_JWT_RSA_PEM = "key"; }
        { systemd.services.vss-server.serviceConfig.Environment = [ "VSS_JWT_RSA_PEM=key" ]; }
        { systemd.services.vss-server.serviceConfig.PassEnvironment = "VSS_JWT_RSA_PEM"; }
        { systemd.services.vss-server.serviceConfig.EnvironmentFile = "/run/secrets/vss"; }
        { systemd.settings.Manager.DefaultEnvironment = "VSS_JWT_RSA_PEM=key"; }
      ];
      expected = [
        [ "systemd.services.vss-server.environment" ]
        [ "systemd.globalEnvironment" ]
        [ "systemd.services.vss-server.serviceConfig.Environment" ]
        [ "systemd.services.vss-server.serviceConfig.PassEnvironment" ]
        [ "systemd.services.vss-server.serviceConfig.EnvironmentFile" ]
        [ "systemd.settings.Manager.DefaultEnvironment" ]
      ];
    };
    testOtherEnvironment = {
      expr = failing { systemd.services.vss-server.environment.RUST_BACKTRACE = "1"; };
      expected = [ ];
    };
    # A null value is dropped from the unit, so it masks the global one.
    testMaskedJwtKey = {
      expr = failing {
        systemd.globalEnvironment.VSS_JWT_RSA_PEM = "key";
        systemd.services.vss-server.environment.VSS_JWT_RSA_PEM = null;
      };
      expected = [ ];
    };
    testLoopbackWithoutFirewall = {
      expr = failing {
        services.lsp.vss-server.bindAddress = "127.0.0.2";
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testBeyondLoopbackWithFirewall = {
      expr = failing { services.lsp.vss-server.bindAddress = "0.0.0.0"; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.lsp.vss-server.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.lsp.vss-server.bindAddress" ];
    };
    testBeyondLoopbackWithFirewalldAlone = {
      expr = failing {
        services.lsp.vss-server.bindAddress = "0.0.0.0";
        networking.firewall.enable = false;
        services.firewalld.enable = true;
      };
      expected = [ "services.lsp.vss-server.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.lsp.vss-server.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.vss-server.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.lsp.vss-server = {
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ ];
    };
    testBackupOnAnotherDisk = {
      expr = failing (backupIn "/mnt/backup/vss");
      expected = [ ];
    };
    testBackupInState = {
      expr = failing (backupIn "/var/lib/vss-postgresql/backup");
      expected = [ "services.lsp.vss-server.backup.directory" ];
    };
    testBackupAboveState = {
      expr = failing (backupIn "/var/lib");
      expected = [ "services.lsp.vss-server.backup.directory" ];
    };
    # Each unit has its own /tmp, and /run's directories go at stop.
    testBackupInTmp = {
      expr = failing (backupIn "/tmp/vss");
      expected = [ "services.lsp.vss-server.backup.directory" ];
    };
    testBackupInRun = {
      expr = failing (backupIn "/run/vss");
      expected = [ "services.lsp.vss-server.backup.directory" ];
    };
    testBackupTypes = {
      expr = map admitted [
        "/mnt/backup/vss"
        "/mnt/backup/vss/"
        "/mnt/../var/lib/vss-postgresql"
        "/mnt/./vss"
        "relative/vss"
        "/mnt/back up"
      ];
      expected = [
        true
        false
        false
        false
        false
        false
      ];
    };
    testOldNameReachesOption = {
      expr = failing { services.vss-server.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.vss-server.firewall.interfaces" ];
    };
  };
in
pkgs.runCommand "vss-server-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
