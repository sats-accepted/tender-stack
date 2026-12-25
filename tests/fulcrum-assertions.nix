# Spec 03: Fulcrum, the module's assertions and its package's place in the unit, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;

  configWith =
    settings:
    (pkgs.nixos [
      module
      {
        services.lsp.fulcrum.mutinynet.enable = true;
        system.stateVersion = lib.trivial.release;
      }
      settings
    ]).config;

  # The option named first by each services.lsp.fulcrum assertion that fails.
  # Conditions first: other modules' messages may not evaluate while their assertions hold.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.lsp.fulcrum." a.message
      ) (configWith settings).assertions
    );

  # A build without meta.mainProgram, matching spec 03's bin/Fulcrum contract.
  stand-in = pkgs.runCommand "fulcrum" { } "mkdir -p $out/bin && touch $out/bin/Fulcrum";

  wrong = lib.runTests {
    testExecStart = {
      expr =
        lib.hasPrefix "${stand-in}/bin/Fulcrum "
          (configWith { services.lsp.fulcrum.mutinynet.package = stand-in; })
          .systemd.services.fulcrum-mutinynet.serviceConfig.ExecStart;
      expected = true;
    };
    testLoopbackWithoutFirewall = {
      expr = failing { networking.firewall.enable = false; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.lsp.fulcrum.mutinynet.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.lsp.fulcrum.mutinynet.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.lsp.fulcrum.mutinynet.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.lsp.fulcrum.mutinynet.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.lsp.fulcrum.mutinynet = {
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ ];
    };
    testUnmanagedFirewall = {
      expr = failing {
        services.lsp.fulcrum.mutinynet = {
          bindAddress = "::";
          firewall.managed = false;
        };
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testMountOverSymlink = {
      expr = failing {
        fileSystems."/var/lib/fulcrum-mutinynet" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.lsp.fulcrum.mutinynet:" ];
    };
    testMountBelowSymlink = {
      expr = failing {
        fileSystems."/var/lib/fulcrum-mutinynet/db" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.lsp.fulcrum.mutinynet:" ];
    };
    testMountBelowPrivate = {
      expr = failing {
        fileSystems."/var/lib/private/fulcrum-mutinynet/db" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.lsp.fulcrum.mutinynet:" ];
    };
    testMountPointNotName = {
      expr = failing {
        fileSystems.fulcrum-data = {
          mountPoint = "/var/lib/fulcrum-mutinynet";
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.lsp.fulcrum.mutinynet:" ];
    };
    testMountOverPrivate = {
      expr = failing {
        fileSystems."/var/lib/private/fulcrum-mutinynet" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ ];
    };
    testMountOverPrivateNotName = {
      expr = failing {
        fileSystems.fulcrum-data = {
          mountPoint = "/var/lib/private/fulcrum-mutinynet";
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ ];
    };
    testDefaultPorts = {
      expr =
        let
          cfg = configWith { };
        in
        lib.mapAttrs (_: n: n.port) cfg.services.lsp.fulcrum;
      expected = {
        mainnet = 50001;
        mutinynet = 60001;
        regtest = 60401;
        testnet4 = 40001;
        signet = 60601;
      };
    };
  };
  ipv6Conf = builtins.elemAt (lib.splitString " "
    (configWith { services.lsp.fulcrum.mutinynet.bindAddress = "::1"; })
    .systemd.services.fulcrum-mutinynet.serviceConfig.ExecStart
  ) 1;
in
pkgs.runCommand "fulcrum-assertions" { } (
  if wrong == [ ] then
    ''
      grep -qx 'tcp = ::1:60001' ${ipv6Conf}
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
