# Spec: specs/architecture.md: VSS, the module's assertions and its package's place in the unit, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  configWith =
    settings:
    (evalNixos [
      module
      {
        services.tender-stack.vss-server.regtest.enable = true;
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
          lib.hasPrefix "services.tender-stack.vss-server." a.message
          || lib.hasPrefix "systemd.services.vss-server-" a.message
          || lib.hasPrefix "systemd.globalEnvironment " a.message
          || lib.hasPrefix "systemd.settings.Manager." a.message
        )
      ) (configWith settings).assertions
    );

  # Named unlike its binary, so getExe would point at bin/vss-server-stand-in; no passthru.tender-stack.
  stand-in =
    pkgs.runCommand "vss-server-stand-in" { }
      "mkdir -p $out/bin && touch $out/bin/vss-server";
  signing = stand-in.overrideAttrs { passthru.tender-stack.signatureAuth = true; };

  backupIn = directory: {
    services.tender-stack.vss-server.regtest.backup = {
      enable = true;
      inherit directory;
    };
  };

  # Whether the directory's type admits it.
  admitted =
    directory:
    let
      inherit
        (evalNixos [
          module
          { system.stateVersion = lib.trivial.release; }
          (backupIn directory)
        ])
        config
        ;
    in
    (builtins.tryEval config.services.tender-stack.vss-server.regtest.backup.directory).success;

  bodySizeAdmitted =
    size:
    let
      inherit
        (evalNixos [
          module
          {
            system.stateVersion = lib.trivial.release;
            services.tender-stack.vss-server.regtest.maxRequestBodySize = size;
          }
        ])
        config
        ;
    in
    (builtins.tryEval config.services.tender-stack.vss-server.regtest.maxRequestBodySize).success;

  admittedEndpoint =
    endpoint:
    let
      inherit
        (evalNixos [
          module
          {
            system.stateVersion = lib.trivial.release;
            services.tender-stack.vss-server.regtest.backup = {
              enable = true;
              type = "s3";
              encryption = {
                enable = true;
                passphraseFile = "/run/secrets/pass";
              };
              s3 = {
                bucket = "vss-backups";
                inherit endpoint;
                region = "us-east-1";
                keyFile = "/run/secrets/key";
                secretKeyFile = "/run/secrets/secret";
              };
            };
          }
        ])
        config
        ;
    in
    (builtins.tryEval config.services.tender-stack.vss-server.regtest.backup.s3.endpoint).success;

  admittedS3Path =
    path:
    let
      inherit
        (evalNixos [
          module
          {
            system.stateVersion = lib.trivial.release;
            services.tender-stack.vss-server.regtest.backup = {
              enable = true;
              type = "s3";
              encryption = {
                enable = true;
                passphraseFile = "/run/secrets/pass";
              };
              s3 = {
                bucket = "vss-backups";
                endpoint = "s3.example.test";
                region = "us-east-1";
                inherit path;
                keyFile = "/run/secrets/key";
                secretKeyFile = "/run/secrets/secret";
              };
            };
          }
        ])
        config
        ;
    in
    (builtins.tryEval config.services.tender-stack.vss-server.regtest.backup.s3.path).success;

  admittedSecretPath =
    field: val:
    let
      base = {
        enable = true;
        type = "s3";
        encryption = {
          enable = true;
          passphraseFile = "/run/secrets/pass";
        };
        s3 = {
          bucket = "vss-backups";
          endpoint = "s3.example.test";
          region = "us-east-1";
          keyFile = "/run/secrets/key";
          secretKeyFile = "/run/secrets/secret";
          caCertFile = null;
        };
      };
      backup =
        if field == "passphraseFile" then
          base
          // {
            encryption = base.encryption // {
              passphraseFile = val;
            };
          }
        else
          base
          // {
            s3 = base.s3 // {
              ${field} = val;
            };
          };
      inherit
        (evalNixos [
          module
          {
            system.stateVersion = lib.trivial.release;
            services.tender-stack.vss-server.regtest.backup = backup;
          }
        ])
        config
        ;
      target =
        if field == "passphraseFile" then
          config.services.tender-stack.vss-server.regtest.backup.encryption.passphraseFile
        else
          config.services.tender-stack.vss-server.regtest.backup.s3.${field};
    in
    (builtins.tryEval target).success;

  s3Backup = {
    enable = true;
    type = "s3";
    encryption = {
      enable = true;
      passphraseFile = "/run/secrets/pass";
    };
    s3 = {
      bucket = "vss-backups";
      endpoint = "s3.example.test:7070";
      region = "us-east-1";
      path = "/lsp-vss";
      uriStyle = "path";
      keyFile = "/run/secrets/key";
      secretKeyFile = "/run/secrets/secret";
      caCertFile = "/etc/ssl/certs/s3-ca.crt";
    };
  };

  encPosixBackup = {
    enable = true;
    directory = "/mnt/backup/vss";
    encryption = {
      enable = true;
      passphraseFile = "/run/secrets/pass";
    };
  };

  posixCfg = configWith { services.tender-stack.vss-server.regtest.backup = encPosixBackup; };
  s3Cfg = configWith { services.tender-stack.vss-server.regtest.backup = s3Backup; };

  wrapperOf =
    cfg:
    lib.findSingle (
      p: lib.getName p == "pgbackrest-vss-regtest-postgresql"
    ) (throw "missing wrapper") (throw "multiple wrappers") cfg.environment.systemPackages;

  posixWrapper = wrapperOf posixCfg;
  s3Wrapper = wrapperOf s3Cfg;

  wrong = lib.runTests {
    testDefaultPorts = {
      expr = lib.mapAttrs (_: c: c.port) (configWith { }).services.tender-stack.vss-server;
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
        (configWith { services.tender-stack.vss-server.regtest.package = signing; })
        .systemd.services.vss-server-regtest.serviceConfig.ExecStart;
      expected = "${signing}/bin/vss-server";
    };
    testUndeclaredPackage = {
      expr = failing { services.tender-stack.vss-server.regtest.package = stand-in; };
      expected = [ "services.tender-stack.vss-server.regtest.package" ];
    };
    testDeclaredPackage = {
      expr = failing { services.tender-stack.vss-server.regtest.package = signing; };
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
        services.tender-stack.vss-server.mainnet = {
          enable = true;
          acknowledgeNoBackup = true;
        };
        systemd.services.vss-server-mainnet.environment.VSS_JWT_RSA_PEM = "key";
      };
      expected = [ "systemd.services.vss-server-mainnet.environment" ];
    };
    testMainnetRequiresBackup = {
      expr = {
        noBackup = failing {
          services.tender-stack.vss-server.mainnet.enable = true;
        };
        withBackup = failing {
          services.tender-stack.vss-server.mainnet = {
            enable = true;
            backup = {
              enable = true;
              directory = "/mnt/backup/vss-mainnet";
            };
          };
        };
        withAck = failing {
          services.tender-stack.vss-server.mainnet = {
            enable = true;
            acknowledgeNoBackup = true;
          };
        };
        backupAndAckConflict = failing {
          services.tender-stack.vss-server.mainnet = {
            enable = true;
            acknowledgeNoBackup = true;
            backup = {
              enable = true;
              directory = "/mnt/backup/vss-mainnet";
            };
          };
        };
        regtestNoBackup = failing { };
      };
      expected = {
        noBackup = [ "services.tender-stack.vss-server.mainnet.backup.enable" ];
        withBackup = [ ];
        withAck = [ ];
        backupAndAckConflict = [ "services.tender-stack.vss-server.mainnet.acknowledgeNoBackup" ];
        regtestNoBackup = [ ];
      };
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
          (configWith { services.tender-stack.vss-server.regtest.maxRequestBodySize = 1024; })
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
        services.tender-stack.vss-server.regtest.bindAddress = "127.0.0.2";
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testBeyondLoopbackWithFirewall = {
      expr = failing { services.tender-stack.vss-server.regtest.bindAddress = "0.0.0.0"; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.tender-stack.vss-server.regtest.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.tender-stack.vss-server.regtest.bindAddress" ];
    };
    testBeyondLoopbackWithFirewalldAlone = {
      expr = failing {
        services.tender-stack.vss-server.regtest.bindAddress = "0.0.0.0";
        networking.firewall.enable = false;
        services.firewalld.enable = true;
      };
      expected = [ "services.tender-stack.vss-server.regtest.bindAddress" ];
    };
    testUnmanagedFirewallBeyondLoopback = {
      expr = failing {
        services.tender-stack.vss-server.regtest = {
          bindAddress = "0.0.0.0";
          firewall.managed = false;
        };
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testUnmanagedFirewallWithFirewalld = {
      expr = failing {
        services.tender-stack.vss-server.regtest = {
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
        services.tender-stack.vss-server.regtest = {
          bindAddress = "0.0.0.0";
          firewall = {
            managed = false;
            interfaces = [ "eth1" ];
          };
        };
      };
      expected = [ "services.tender-stack.vss-server.regtest.firewall.interfaces" ];
    };
    testIpv6LoopbackWithoutFirewall = {
      expr = map failing [
        {
          services.tender-stack.vss-server.regtest.bindAddress = "::1";
          networking.firewall.enable = false;
        }
        {
          services.tender-stack.vss-server.regtest.bindAddress = "0::1";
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
        services.tender-stack.vss-server.regtest = {
          bindAddress = "0::1";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ "services.tender-stack.vss-server.regtest.firewall.interfaces" ];
    };
    testIpv6BindAddressFormatted = {
      expr =
        (configWith { services.tender-stack.vss-server.regtest.bindAddress = "::1"; })
        .systemd.services.vss-server-regtest.environment.VSS_BIND_ADDRESS;
      expected = "[::1]:18080";
    };
    testInterfaceOnLoopback = {
      expr = failing { services.tender-stack.vss-server.regtest.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.tender-stack.vss-server.regtest.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.tender-stack.vss-server.regtest = {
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
      expected = [ "services.tender-stack.vss-server.regtest.backup.directory" ];
    };
    testBackupAboveState = {
      expr = failing (backupIn "/var/lib");
      expected = [ "services.tender-stack.vss-server.regtest.backup.directory" ];
    };
    # Each unit has its own /tmp, and /run's directories go at stop.
    testBackupInTmp = {
      expr = failing (backupIn "/tmp/vss");
      expected = [ "services.tender-stack.vss-server.regtest.backup.directory" ];
    };
    testBackupInRun = {
      expr = failing (backupIn "/run/vss");
      expected = [ "services.tender-stack.vss-server.regtest.backup.directory" ];
    };
    testBackupsShareDirectoryAcrossNetworks = {
      expr = failing {
        services.tender-stack.vss-server.regtest.backup = {
          enable = true;
          directory = "/mnt/backup/vss";
        };
        services.tender-stack.vss-server.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/mnt/backup/vss/mainnet";
          };
        };
      };
      expected = [
        "services.tender-stack.vss-server.mainnet.backup.directory"
        "services.tender-stack.vss-server.regtest.backup.directory"
      ];
    };
    testBackupInOtherNetworkState = {
      expr = failing {
        services.tender-stack.vss-server.mainnet = {
          enable = true;
          backup = {
            enable = true;
            directory = "/var/lib/vss-regtest-postgresql/backup";
          };
        };
      };
      expected = [ "services.tender-stack.vss-server.mainnet.backup.directory" ];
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
    testBackupStorePathsRejected = {
      expr = [
        (admittedSecretPath "passphraseFile" "/run/secrets/pass")
        (admittedSecretPath "passphraseFile" "/run/secrets/%u-pass")
        (admittedSecretPath "passphraseFile" (builtins.toFile "pass" "secret"))
        (admittedSecretPath "passphraseFile" "${pkgs.hello}/bin/hello")
        (admittedSecretPath "keyFile" (builtins.toFile "key" "secret"))
        (admittedSecretPath "keyFile" "/run/secrets/%i-key")
        (admittedSecretPath "secretKeyFile" (builtins.toFile "skey" "secret"))
        (admittedSecretPath "secretKeyFile" "/run/secrets/%h-skey")
        (admittedSecretPath "caCertFile" (builtins.toFile "ca" "cert"))
        (admittedSecretPath "caCertFile" "/etc/%i-ca.crt")
      ];
      expected = [
        true
        false
        false
        false
        false
        false
        false
        false
        false
        false
      ];
    };
    testBackupS3EndpointRejectsPlainHttp = {
      expr = map admittedEndpoint [
        "s3.example.test"
        "127.0.0.1:7070"
        "https://s3.example.test:7070"
        "[::1]:7070"
        "http://s3.example.test:7070"
        "HTTP://s3.example.test:7070"
        "ftp://s3.example.test"
        "https://s3.example.test/bucket"
        "s3.example.test/path"
        "s3.example.test:0"
        "s3.example.test:70000"
      ];
      expected = [
        true
        true
        true
        true
        false
        false
        false
        false
        false
        false
        false
      ];
    };
    testBackupS3Path = {
      expr = map admittedS3Path [
        "/"
        "/lsp-vss"
        "/a/b"
        "lsp-vss"
        "//"
        "/a//b"
        "/a/"
      ];
      expected = [
        true
        true
        true
        false
        false
        false
        false
      ];
    };
    testBackupTaggedUnionAssertions = {
      expr = {
        posixMissingDir = failing { services.tender-stack.vss-server.regtest.backup.enable = true; };
        posixWithS3 = failing {
          services.tender-stack.vss-server.regtest.backup = {
            enable = true;
            directory = "/mnt/backup/vss";
            inherit (s3Backup) s3;
          };
        };
        s3WithDir = failing {
          services.tender-stack.vss-server.regtest.backup = s3Backup // {
            directory = "/mnt/backup/vss";
          };
        };
        s3MissingS3 = failing {
          services.tender-stack.vss-server.regtest.backup = {
            enable = true;
            type = "s3";
            encryption = {
              enable = true;
              passphraseFile = "/run/secrets/pass";
            };
          };
        };
        s3WithoutEncryption = failing {
          services.tender-stack.vss-server.regtest.backup = s3Backup // {
            encryption = {
              enable = false;
              passphraseFile = null;
            };
          };
        };
        encryptionMissingPassphrase = failing {
          services.tender-stack.vss-server.regtest.backup = {
            enable = true;
            directory = "/mnt/backup/vss";
            encryption.enable = true;
          };
        };
        passphraseWithoutEncryption = failing {
          services.tender-stack.vss-server.regtest.backup = {
            enable = true;
            directory = "/mnt/backup/vss";
            encryption = {
              enable = false;
              passphraseFile = "/run/secrets/pass";
            };
          };
        };
        validEncryptedPosix = failing { services.tender-stack.vss-server.regtest.backup = encPosixBackup; };
        validS3 = failing { services.tender-stack.vss-server.regtest.backup = s3Backup; };
        s3HostStyleValid = failing {
          services.tender-stack.vss-server.regtest.backup = s3Backup // {
            s3 = s3Backup.s3 // {
              endpoint = "s3.example.test";
              uriStyle = "host";
            };
          };
        };
        s3HostStyleIpv4 = failing {
          services.tender-stack.vss-server.regtest.backup = s3Backup // {
            s3 = s3Backup.s3 // {
              endpoint = "127.0.0.1:7070";
              uriStyle = "host";
            };
          };
        };
        s3HostStyleIpv6 = failing {
          services.tender-stack.vss-server.regtest.backup = s3Backup // {
            s3 = s3Backup.s3 // {
              endpoint = "[::1]:7070";
              uriStyle = "host";
            };
          };
        };
        s3HostStyleDottedBucket = failing {
          services.tender-stack.vss-server.regtest.backup = s3Backup // {
            s3 = s3Backup.s3 // {
              endpoint = "s3.example.test";
              bucket = "vss.backups";
              uriStyle = "host";
            };
          };
        };
      };
      expected = {
        posixMissingDir = [ "services.tender-stack.vss-server.regtest.backup.directory" ];
        posixWithS3 = [ "services.tender-stack.vss-server.regtest.backup.s3" ];
        s3WithDir = [ "services.tender-stack.vss-server.regtest.backup.directory" ];
        s3MissingS3 = [ "services.tender-stack.vss-server.regtest.backup.s3" ];
        s3WithoutEncryption = [ "services.tender-stack.vss-server.regtest.backup.encryption.enable" ];
        encryptionMissingPassphrase = [
          "services.tender-stack.vss-server.regtest.backup.encryption.passphraseFile"
        ];
        passphraseWithoutEncryption = [
          "services.tender-stack.vss-server.regtest.backup.encryption.passphraseFile"
        ];
        validEncryptedPosix = [ ];
        validS3 = [ ];
        s3HostStyleValid = [ ];
        s3HostStyleIpv4 = [ "services.tender-stack.vss-server.regtest.backup.s3.uriStyle" ];
        s3HostStyleIpv6 = [ "services.tender-stack.vss-server.regtest.backup.s3.uriStyle" ];
        s3HostStyleDottedBucket = [ "services.tender-stack.vss-server.regtest.backup.s3.uriStyle" ];
      };
    };
    testBackupIsolationAndCredentials = {
      expr =
        let
          units = [
            "vss-regtest-postgresql"
            "vss-regtest-postgresql-backup"
            "vss-regtest-postgresql-backup-check"
          ];
          pSc = u: posixCfg.systemd.services.${u}.serviceConfig;
          sSc = u: s3Cfg.systemd.services.${u}.serviceConfig;
        in
        {
          posixPrivateNetwork = map (u: (pSc u).PrivateNetwork) units;
          posixAddressFamilies = map (u: (pSc u).RestrictAddressFamilies) units;
          posixCreds = map (u: (pSc u).LoadCredential) units;
          posixJobWants = map (u: posixCfg.systemd.services.${u}.wants) (lib.tail units);
          posixJobAfter = map (u: posixCfg.systemd.services.${u}.after) (lib.tail units);
          s3HasPrivateNetwork = map (u: (sSc u) ? PrivateNetwork) units;
          s3HasIpDeny = map (u: (sSc u) ? IPAddressDeny) units;
          s3Inaccessible = map (u: (sSc u).InaccessiblePaths) units;
          s3AddressFamilies = map (u: (sSc u).RestrictAddressFamilies) units;
          s3Creds = map (u: (sSc u).LoadCredential) units;
          s3JobWants = map (u: s3Cfg.systemd.services.${u}.wants) (lib.tail units);
          s3JobAfter = map (u: s3Cfg.systemd.services.${u}.after) (lib.tail units);
          s3PgNoListen = lib.hasInfix "-c listen_addresses=" (sSc "vss-regtest-postgresql").ExecStart;
        };
      expected = {
        posixPrivateNetwork = [
          true
          true
          true
        ];
        posixAddressFamilies = [
          [ "AF_UNIX" ]
          [ "AF_UNIX" ]
          [ "AF_UNIX" ]
        ];
        posixCreds = [
          [ "pgbackrest-cipher-pass:/run/secrets/pass" ]
          [ "pgbackrest-cipher-pass:/run/secrets/pass" ]
          [ "pgbackrest-cipher-pass:/run/secrets/pass" ]
        ];
        posixJobWants = [
          [ ]
          [ ]
        ];
        posixJobAfter = [
          [ "vss-regtest-postgresql.service" ]
          [ "vss-regtest-postgresql.service" ]
        ];
        s3HasPrivateNetwork = [
          false
          false
          false
        ];
        s3HasIpDeny = [
          false
          false
          false
        ];
        s3Inaccessible = [
          [ "-/run/dbus" ]
          [ "-/run/dbus" ]
          [ "-/run/dbus" ]
        ];
        s3AddressFamilies = [
          [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ]
          [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ]
          [
            "AF_UNIX"
            "AF_INET"
            "AF_INET6"
          ]
        ];
        s3Creds = [
          [
            "pgbackrest-cipher-pass:/run/secrets/pass"
            "pgbackrest-s3-key:/run/secrets/key"
            "pgbackrest-s3-key-secret:/run/secrets/secret"
          ]
          [
            "pgbackrest-cipher-pass:/run/secrets/pass"
            "pgbackrest-s3-key:/run/secrets/key"
            "pgbackrest-s3-key-secret:/run/secrets/secret"
          ]
          [
            "pgbackrest-cipher-pass:/run/secrets/pass"
            "pgbackrest-s3-key:/run/secrets/key"
            "pgbackrest-s3-key-secret:/run/secrets/secret"
          ]
        ];
        s3JobWants = [
          [ "network-online.target" ]
          [ "network-online.target" ]
        ];
        s3JobAfter = [
          [
            "vss-regtest-postgresql.service"
            "network-online.target"
          ]
          [
            "vss-regtest-postgresql.service"
            "network-online.target"
          ]
        ];
        s3PgNoListen = true;
      };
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
          m:
          lib.hasInfix "services.vss-server" m && lib.hasInfix "services.tender-stack.vss-server.<network>" m
        ) msgs;
      expected = true;
    };
  };
in
pkgs.runCommand "vss-server-assertions" { } (
  if wrong == [ ] then
    ''
      set -euo pipefail
      posix_conf=$(grep -oE '/nix/store/[^ ]+-vss-regtest-postgresql-pgbackrest\.conf' ${posixWrapper}/bin/pgbackrest-vss-regtest-postgresql | head -1)
      s3_conf=$(grep -oE '/nix/store/[^ ]+-vss-regtest-postgresql-pgbackrest\.conf' ${s3Wrapper}/bin/pgbackrest-vss-regtest-postgresql | head -1)
      grep -qE '^cmd=/nix/store/.+-pgbackrest-vss-regtest-postgresql-cmd$' "$posix_conf"
      grep -qxF 'repo1-path=/mnt/backup/vss' "$posix_conf"
      grep -qxF 'repo1-symlink=n' "$posix_conf"
      grep -qxF 'repo1-cipher-type=aes-256-cbc' "$posix_conf"
      if grep -qE 'cipher-pass|s3-key|repo1-type=' "$posix_conf"; then exit 1; fi
      grep -qE '^cmd=/nix/store/.+-pgbackrest-vss-regtest-postgresql-cmd$' "$s3_conf"
      grep -qxF 'repo1-type=s3' "$s3_conf"
      grep -qxF 'repo1-path=/lsp-vss' "$s3_conf"
      grep -qxF 'repo1-s3-bucket=vss-backups' "$s3_conf"
      grep -qxF 'repo1-s3-endpoint=s3.example.test:7070' "$s3_conf"
      grep -qxF 'repo1-s3-region=us-east-1' "$s3_conf"
      grep -qxF 'repo1-s3-uri-style=path' "$s3_conf"
      grep -qxF 'repo1-cipher-type=aes-256-cbc' "$s3_conf"
      grep -qxF 'repo1-storage-ca-file=/etc/ssl/certs/s3-ca.crt' "$s3_conf"
      if grep -qE 'repo1-symlink|cipher-pass|s3-key' "$s3_conf"; then exit 1; fi
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
