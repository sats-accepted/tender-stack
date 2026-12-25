# Spec 01: VSS, the module's assertions and its package's place in the unit, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  configWith =
    settings:
    (pkgs.nixos [
      module
      {
        services.lsp.vss-server.regtest.enable = true;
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
          || lib.hasPrefix "systemd.services.vss-server-" a.message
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
    services.lsp.vss-server.regtest.backup = {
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
    (builtins.tryEval config.services.lsp.vss-server.regtest.backup.directory).success;

  bodySizeAdmitted =
    size:
    let
      inherit
        (pkgs.nixos [
          module
          {
            system.stateVersion = lib.trivial.release;
            services.lsp.vss-server.regtest.maxRequestBodySize = size;
          }
        ])
        config
        ;
    in
    (builtins.tryEval config.services.lsp.vss-server.regtest.maxRequestBodySize).success;

  wrong = lib.runTests {
    testDefaultPorts = {
      expr = lib.mapAttrs (_: c: c.port) (configWith { }).services.lsp.vss-server;
      expected = {
        mainnet = 8080;
        regtest = 18080;
        mutinynet = 38080;
        testnet4 = 48080;
        signet = 58080;
      };
    };
    testDatabaseNameUnderscore = {
      expr =
        let
          env = (configWith { }).systemd.services.vss-server-regtest.environment;
        in
        {
          inherit (env) VSS_PSQL_USERNAME VSS_PSQL_DEFAULT_DB VSS_PSQL_VSS_DB;
        };
      expected = {
        VSS_PSQL_USERNAME = "vss-regtest";
        VSS_PSQL_DEFAULT_DB = "vss_regtest";
        VSS_PSQL_VSS_DB = "vss_regtest";
      };
    };
    testExecStart = {
      expr =
        (configWith { services.lsp.vss-server.regtest.package = signing; })
        .systemd.services.vss-server-regtest.serviceConfig.ExecStart;
      expected = "${signing}/bin/vss-server";
    };
    testUndeclaredPackage = {
      expr = failing { services.lsp.vss-server.regtest.package = stand-in; };
      expected = [ "services.lsp.vss-server.regtest.package" ];
    };
    testDeclaredPackage = {
      expr = failing { services.lsp.vss-server.regtest.package = signing; };
      expected = [ ];
    };
    testJwtKey = {
      expr = map failing [
        { systemd.services.vss-server-regtest.environment.VSS_JWT_RSA_PEM = "key"; }
        { systemd.globalEnvironment.VSS_JWT_RSA_PEM = "key"; }
        { systemd.services.vss-server-regtest.serviceConfig.Environment = [ "VSS_JWT_RSA_PEM=key" ]; }
        { systemd.services.vss-server-regtest.serviceConfig.PassEnvironment = "VSS_JWT_RSA_PEM"; }
        { systemd.services.vss-server-regtest.serviceConfig.EnvironmentFile = "/run/secrets/vss"; }
        { systemd.settings.Manager.DefaultEnvironment = "VSS_JWT_RSA_PEM=key"; }
      ];
      expected = [
        [ "systemd.services.vss-server-regtest.environment" ]
        [ "systemd.globalEnvironment" ]
        [ "systemd.services.vss-server-regtest.serviceConfig.Environment" ]
        [ "systemd.services.vss-server-regtest.serviceConfig.PassEnvironment" ]
        [ "systemd.services.vss-server-regtest.serviceConfig.EnvironmentFile" ]
        [ "systemd.settings.Manager.DefaultEnvironment" ]
      ];
    };
    testJwtDisabledNetworkIgnored = {
      expr = failing {
        systemd.services.vss-server-mainnet.environment.VSS_JWT_RSA_PEM = "key";
      };
      expected = [ ];
    };
    testJwtSecondNetwork = {
      expr = failing {
        services.lsp.vss-server.mainnet.enable = true;
        systemd.services.vss-server-mainnet.environment.VSS_JWT_RSA_PEM = "key";
      };
      expected = [ "systemd.services.vss-server-mainnet.environment" ];
    };
    testOtherEnvironment = {
      expr = failing { systemd.services.vss-server-regtest.environment.RUST_BACKTRACE = "1"; };
      expected = [ ];
    };
    # A null value is dropped from the unit, so it masks the global one.
    testMaskedJwtKey = {
      expr = failing {
        systemd.globalEnvironment.VSS_JWT_RSA_PEM = "key";
        systemd.services.vss-server-regtest.environment.VSS_JWT_RSA_PEM = null;
      };
      expected = [ ];
    };
    testMaxRequestBodySize = {
      expr = {
        unset =
          (configWith { }).systemd.services.vss-server-regtest.environment ? VSS_MAX_REQUEST_BODY_SIZE;
        set =
          (configWith { services.lsp.vss-server.regtest.maxRequestBodySize = 1024; })
          .systemd.services.vss-server-regtest.environment.VSS_MAX_REQUEST_BODY_SIZE;
        bounds = map bodySizeAdmitted [
          null
          0
          1
          1073741824
          1073741825
        ];
      };
      expected = {
        unset = false;
        set = "1024";
        bounds = [
          true
          false
          true
          true
          false
        ];
      };
    };
    testLoopbackWithoutFirewall = {
      expr = failing {
        services.lsp.vss-server.regtest.bindAddress = "127.0.0.2";
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testBeyondLoopbackWithFirewall = {
      expr = failing { services.lsp.vss-server.regtest.bindAddress = "0.0.0.0"; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.lsp.vss-server.regtest.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.lsp.vss-server.regtest.bindAddress" ];
    };
    testBeyondLoopbackWithFirewalldAlone = {
      expr = failing {
        services.lsp.vss-server.regtest.bindAddress = "0.0.0.0";
        networking.firewall.enable = false;
        services.firewalld.enable = true;
      };
      expected = [ "services.lsp.vss-server.regtest.bindAddress" ];
    };
    testUnmanagedFirewallBeyondLoopback = {
      expr = failing {
        services.lsp.vss-server.regtest = {
          bindAddress = "0.0.0.0";
          firewall.managed = false;
        };
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testUnmanagedFirewallWithFirewalld = {
      expr = failing {
        services.lsp.vss-server.regtest = {
          bindAddress = "::";
          firewall.managed = false;
        };
        networking.firewall.enable = false;
        services.firewalld.enable = true;
      };
      expected = [ ];
    };
    testUnmanagedFirewallWithInterfaces = {
      expr = failing {
        services.lsp.vss-server.regtest = {
          bindAddress = "0.0.0.0";
          firewall = {
            managed = false;
            interfaces = [ "eth1" ];
          };
        };
      };
      expected = [ "services.lsp.vss-server.regtest.firewall.interfaces" ];
    };
    testIpv6LoopbackWithoutFirewall = {
      expr = map failing [
        {
          services.lsp.vss-server.regtest.bindAddress = "::1";
          networking.firewall.enable = false;
        }
        {
          services.lsp.vss-server.regtest.bindAddress = "0::1";
          networking.firewall.enable = false;
        }
      ];
      expected = [
        [ ]
        [ ]
      ];
    };
    testIpv6InterfaceOnLoopback = {
      expr = failing {
        services.lsp.vss-server.regtest = {
          bindAddress = "0::1";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ "services.lsp.vss-server.regtest.firewall.interfaces" ];
    };
    testIpv6BindAddressFormatted = {
      expr =
        (configWith { services.lsp.vss-server.regtest.bindAddress = "::1"; })
        .systemd.services.vss-server-regtest.environment.VSS_BIND_ADDRESS;
      expected = "[::1]:18080";
    };
    testInterfaceOnLoopback = {
      expr = failing { services.lsp.vss-server.regtest.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.vss-server.regtest.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.lsp.vss-server.regtest = {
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
      expr = failing (backupIn "/var/lib/vss-regtest-postgresql/backup");
      expected = [ "services.lsp.vss-server.regtest.backup.directory" ];
    };
    testBackupAboveState = {
      expr = failing (backupIn "/var/lib");
      expected = [ "services.lsp.vss-server.regtest.backup.directory" ];
    };
    # Each unit has its own /tmp, and /run's directories go at stop.
    testBackupInTmp = {
      expr = failing (backupIn "/tmp/vss");
      expected = [ "services.lsp.vss-server.regtest.backup.directory" ];
    };
    testBackupInRun = {
      expr = failing (backupIn "/run/vss");
      expected = [ "services.lsp.vss-server.regtest.backup.directory" ];
    };
    testBackupsShareDirectoryAcrossNetworks = {
      expr = failing {
        services.lsp.vss-server.regtest.backup = {
          enable = true;
          directory = "/mnt/backup/vss";
        };
        services.lsp.vss-server.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/mnt/backup/vss/mainnet";
          };
        };
      };
      expected = [
        "services.lsp.vss-server.mainnet.backup.directory"
        "services.lsp.vss-server.regtest.backup.directory"
      ];
    };
    testBackupInOtherNetworkState = {
      expr = failing {
        services.lsp.vss-server.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/var/lib/vss-regtest-postgresql/backup";
          };
        };
      };
      expected = [ "services.lsp.vss-server.mainnet.backup.directory" ];
    };
    testBackupTypes = {
      expr = map admitted [
        "/mnt/backup/vss"
        "/mnt/backup/vss/"
        "/mnt/../var/lib/vss-regtest-postgresql"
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
    testOldNameRemoved = {
      expr =
        let
          msgs = map (a: a.message) (
            lib.filter (a: !a.assertion)
              (configWith { services.vss-server.firewall.interfaces = [ "eth1" ]; }).assertions
          );
        in
        lib.any (
          m: lib.hasInfix "services.vss-server" m && lib.hasInfix "services.lsp.vss-server.<network>" m
        ) msgs;
      expected = true;
    };
  };
in
pkgs.runCommand "vss-server-assertions" { } (
  if wrong == [ ] then
    "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
