# Spec 01: VSS, the module's assertions, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  # The option named first by each services.lsp.vss-server assertion that fails.
  failing =
    settings:
    let
      inherit
        (pkgs.nixos [
          module
          {
            services.lsp.vss-server.enable = true;
            system.stateVersion = lib.trivial.release;
          }
          settings
        ])
        config
        ;
    in
    # Conditions first: other modules' messages may not evaluate while their assertions hold.
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (a: !a.assertion && lib.hasPrefix "services.lsp.vss-server." a.message) config.assertions
    );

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
