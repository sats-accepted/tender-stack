# Spec: specs/architecture.md: Fulcrum, the module's assertions and its package's place in the unit, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  configWith =
    settings:
    (evalNixos [
      module
      {
        services.tender-stack.fulcrum.mutinynet.enable = true;
        system.stateVersion = lib.trivial.release;
      }
      settings
    ]).config;

  # The option named first by each services.tender-stack.fulcrum assertion that fails.
  # Conditions first: other modules' messages may not evaluate while their assertions hold.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.fulcrum." a.message
      ) (configWith settings).assertions
    );

  # A build without meta.mainProgram, matching the bin/Fulcrum contract (specs/upstream-evidence.md).
  stand-in = pkgs.runCommand "fulcrum" { } "mkdir -p $out/bin && touch $out/bin/Fulcrum";

  wrong = lib.runTests {
    testExecStart = {
      expr =
        lib.hasPrefix "${stand-in}/bin/Fulcrum "
          (configWith { services.tender-stack.fulcrum.mutinynet.package = stand-in; })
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
        services.tender-stack.fulcrum.mutinynet.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.tender-stack.fulcrum.mutinynet.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.tender-stack.fulcrum.mutinynet.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.tender-stack.fulcrum.mutinynet.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr = failing {
        services.tender-stack.fulcrum.mutinynet = {
          bindAddress = "0.0.0.0";
          firewall.interfaces = [ "eth1" ];
        };
      };
      expected = [ ];
    };
    testUnmanagedFirewall = {
      expr = failing {
        services.tender-stack.fulcrum.mutinynet = {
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
      expected = [ "services.tender-stack.fulcrum.mutinynet:" ];
    };
    testMountBelowSymlink = {
      expr = failing {
        fileSystems."/var/lib/fulcrum-mutinynet/db" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.tender-stack.fulcrum.mutinynet:" ];
    };
    testMountBelowPrivate = {
      expr = failing {
        fileSystems."/var/lib/private/fulcrum-mutinynet/db" = {
          device = "/mnt/hdd/fulcrum";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.tender-stack.fulcrum.mutinynet:" ];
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
      expected = [ "services.tender-stack.fulcrum.mutinynet:" ];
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
        lib.mapAttrs (_: n: n.port) cfg.services.tender-stack.fulcrum;
      expected = {
        mainnet = 50001;
        mutinynet = 60001;
        regtest = 60401;
        testnet4 = 40001;
        signet = 60601;
      };
    };
    testRemoteBitcoind = {
      expr =
        let
          cfg = configWith {
            services.tender-stack.fulcrum.mutinynet.bitcoind.remote = {
              address = "fd00::1";
              port = 38332;
              user = "fulcrum-remote";
              passwordFile = "/run/secrets/fulcrum-rpc-password";
            };
          };
          svc = cfg.systemd.services.fulcrum-mutinynet;
        in
        {
          localBitcoindEnabled = cfg.services.tender-stack.bitcoind.mutinynet.enable;
          inherit (svc) wants after;
          groups = svc.serviceConfig.SupplementaryGroups;
          credential = svc.serviceConfig.LoadCredential;
          wrapped = lib.hasSuffix "-fulcrum-mutinynet-start" (toString svc.serviceConfig.ExecStart);
        };
      expected = {
        localBitcoindEnabled = false;
        wants = [ ];
        after = [ ];
        groups = [ ];
        credential = "rpc-password:/run/secrets/fulcrum-rpc-password";
        wrapped = true;
      };
    };
    testRemoteBitcoindTypes = {
      expr =
        let
          admits =
            overrides:
            (builtins.tryEval (
              let
                x =
                  (configWith {
                    services.tender-stack.fulcrum.mutinynet.bitcoind.remote = {
                      address = "fd00::1";
                      port = 38332;
                      user = "fulcrum-remote";
                      passwordFile = "/run/secrets/fulcrum-rpc-password";
                    }
                    // overrides;
                  }).services.tender-stack.fulcrum.mutinynet.bitcoind.remote;
              in
              builtins.deepSeq x x
            )).success;
        in
        map admits [
          { }
          { user = "a:b"; }
          { user = "__cookie__"; }
          { passwordFile = pkgs.writeText "secret" "nope"; }
          { passwordFile = "/run/secrets/%n-rpc-password"; }
          { port = 0; }
          { address = "fe80::1"; }
          { address = "::ffff:127.0.0.1"; }
          { address = "0.0.0.0"; }
          { address = "::"; }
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
  };
  ipv6Conf = builtins.elemAt (lib.splitString " "
    (configWith { services.tender-stack.fulcrum.mutinynet.bindAddress = "::1"; })
    .systemd.services.fulcrum-mutinynet.serviceConfig.ExecStart
  ) 1;
  remoteStart =
    (configWith {
      services.tender-stack.fulcrum.mutinynet.bitcoind.remote = {
        address = "fd00::1";
        port = 38332;
        user = "fulcrum-remote";
        passwordFile = "/run/secrets/fulcrum-rpc-password";
      };
    }).systemd.services.fulcrum-mutinynet.serviceConfig.ExecStart;
in
pkgs.runCommand "fulcrum-assertions" { } (
  if wrong == [ ] then
    ''
      grep -qx 'tcp = ::1:60001' ${ipv6Conf}
      rconf=$(awk '/^exec / { print $NF }' ${remoteStart})
      grep -qx 'bitcoind = fd00::1:38332' "$rconf"
      if grep -q '^rpccookie ' "$rconf"; then exit 1; fi
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
