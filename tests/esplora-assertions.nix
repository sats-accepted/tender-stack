# Spec: specs/architecture.md: Esplora, the module's assertions and the command line it writes, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  configWith =
    settings:
    (evalNixos [
      module
      {
        services.tender-stack.esplora.mutinynet.enable = true;
        system.stateVersion = lib.trivial.release;
      }
      settings
    ]).config;

  # The option named first by each services.tender-stack.esplora assertion that fails.
  # Conditions first: other modules' messages may not evaluate while their assertions hold.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.esplora." a.message
      ) (configWith settings).assertions
    );

  unit = network: settings: (configWith settings).systemd.services."esplora-${network}".serviceConfig;
  args = network: settings: lib.tail (lib.splitString " " (unit network settings).ExecStart);

  only = network: {
    services.tender-stack.esplora.mutinynet.enable = lib.mkForce false;
    services.tender-stack.esplora.${network}.enable = true;
  };
  mainnet = only "mainnet";
  regtest = only "regtest";
  testnet4 = only "testnet4";
  signet = only "signet";

  stand-in = pkgs.runCommand "electrs" { } "mkdir -p $out/bin && touch $out/bin/electrs";

  wrong = lib.runTests {
    testExecStart = {
      expr =
        lib.hasPrefix "${stand-in}/bin/electrs "
          (unit "mutinynet" {
            services.tender-stack.esplora.mutinynet.package = stand-in;
          }).ExecStart;
      expected = true;
    };
    testMutinynetLight = {
      expr = args "mutinynet" { };
      expected = [
        "--network=signet"
        "--jsonrpc-import"
        "--daemon-dir=/run/esplora-mutinynet"
        "--daemon-rpc-addr=127.0.0.1:38332"
        "--daemon-rpc-conn-max-age=20"
        "--db-dir=/var/lib/esplora-mutinynet/light"
        "--http-addr=127.0.0.1:3003"
        "--electrum-rpc-addr=127.0.0.1:0"
        "--monitoring-addr=127.0.0.1:0"
        "--lightmode"
      ];
    };
    testFullModeDirectory = {
      expr =
        let
          settings.services.tender-stack.esplora.mutinynet.lightMode = false;
        in
        {
          lightmode = lib.elem "--lightmode" (args "mutinynet" settings);
          db = lib.elem "--db-dir=/var/lib/esplora-mutinynet/full" (args "mutinynet" settings);
          mounts = (configWith settings).systemd.services.esplora-mutinynet.unitConfig.RequiresMountsFor;
        };
      expected = {
        lightmode = false;
        db = true;
        mounts = [ "/var/lib/private/esplora-mutinynet" ];
      };
    };
    testMainnet = {
      expr = args "mainnet" mainnet;
      expected = [
        "--network=mainnet"
        "--jsonrpc-import"
        "--daemon-dir=/run/esplora-mainnet"
        "--daemon-rpc-addr=127.0.0.1:8332"
        "--daemon-rpc-conn-max-age=20"
        "--db-dir=/var/lib/esplora-mainnet/light"
        "--http-addr=127.0.0.1:3000"
        "--electrum-rpc-addr=127.0.0.1:0"
        "--monitoring-addr=127.0.0.1:0"
        "--lightmode"
      ];
    };
    testRegtest = {
      expr = args "regtest" regtest;
      expected = [
        "--network=regtest"
        "--jsonrpc-import"
        "--daemon-dir=/run/esplora-regtest"
        "--daemon-rpc-addr=127.0.0.1:18443"
        "--daemon-rpc-conn-max-age=20"
        "--db-dir=/var/lib/esplora-regtest/light"
        "--http-addr=127.0.0.1:3002"
        "--electrum-rpc-addr=127.0.0.1:0"
        "--monitoring-addr=127.0.0.1:0"
        "--lightmode"
      ];
    };
    testTestnet4 = {
      expr = args "testnet4" testnet4;
      expected = [
        "--network=testnet4"
        "--jsonrpc-import"
        "--daemon-dir=/run/esplora-testnet4"
        "--daemon-rpc-addr=127.0.0.1:48332"
        "--daemon-rpc-conn-max-age=20"
        "--db-dir=/var/lib/esplora-testnet4/light"
        "--http-addr=127.0.0.1:3004"
        "--electrum-rpc-addr=127.0.0.1:0"
        "--monitoring-addr=127.0.0.1:0"
        "--lightmode"
      ];
    };
    testSignet = {
      expr = args "signet" signet;
      expected = [
        "--network=signet"
        "--jsonrpc-import"
        "--daemon-dir=/run/esplora-signet"
        "--daemon-rpc-addr=127.0.0.1:58332"
        "--daemon-rpc-conn-max-age=20"
        "--db-dir=/var/lib/esplora-signet/light"
        "--http-addr=127.0.0.1:3005"
        "--electrum-rpc-addr=127.0.0.1:0"
        "--monitoring-addr=127.0.0.1:0"
        "--lightmode"
      ];
    };
    testTurnsOnBitcoind = {
      expr = (configWith { }).services.tender-stack.bitcoind.mutinynet.enable;
      expected = true;
    };
    testPrunedBitcoindFails = {
      expr = failing { services.tender-stack.bitcoind.mutinynet.prune = 550; };
      expected = [ "services.tender-stack.esplora.mutinynet" ];
    };
    testLoopbackWithoutFirewall = {
      expr = failing { networking.firewall.enable = false; };
      expected = [ ];
    };
    testBeyondLoopbackWithoutFirewall = {
      expr = failing {
        # RFC 5737's documentation range: any address outside 127/8 counts.
        services.tender-stack.esplora.mutinynet.bindAddress = "192.0.2.1";
        networking.firewall.enable = false;
      };
      expected = [ "services.tender-stack.esplora.mutinynet.bindAddress" ];
    };
    testInterfaceOnLoopback = {
      expr = failing { services.tender-stack.esplora.mutinynet.firewall.interfaces = [ "eth1" ]; };
      expected = [ "services.tender-stack.esplora.mutinynet.firewall.interfaces" ];
    };
    testInterfaceBeyondLoopback = {
      expr =
        let
          settings.services.tender-stack.esplora.mutinynet = {
            bindAddress = "0.0.0.0";
            firewall.interfaces = [ "eth1" ];
          };
        in
        {
          failing = failing settings;
          ports = (configWith settings).networking.firewall.interfaces.eth1.allowedTCPPorts;
        };
      expected = {
        failing = [ ];
        ports = [ 3003 ];
      };
    };
    testUnmanagedFirewall = {
      expr = failing {
        services.tender-stack.esplora.mutinynet = {
          bindAddress = "::";
          firewall.managed = false;
        };
        networking.firewall.enable = false;
      };
      expected = [ ];
    };
    testIpv6HttpAddr = {
      expr = lib.elem "--http-addr=[::1]:3003" (
        args "mutinynet" { services.tender-stack.esplora.mutinynet.bindAddress = "::1"; }
      );
      expected = true;
    };
    testMountOverSymlink = {
      expr = failing {
        fileSystems."/var/lib/esplora-mutinynet" = {
          device = "/mnt/index/esplora";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.tender-stack.esplora.mutinynet:" ];
    };
    testMountBelowSymlink = {
      expr = failing {
        fileSystems."/var/lib/esplora-mutinynet/light" = {
          device = "/mnt/index/esplora";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.tender-stack.esplora.mutinynet:" ];
    };
    testMountBelowPrivate = {
      expr = failing {
        fileSystems."/var/lib/private/esplora-mutinynet/light" = {
          device = "/mnt/index/esplora";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.tender-stack.esplora.mutinynet:" ];
    };
    testMountPointNotName = {
      expr = failing {
        fileSystems.index = {
          mountPoint = "/var/lib/esplora-mutinynet";
          device = "/mnt/index/esplora";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ "services.tender-stack.esplora.mutinynet:" ];
    };
    testMountOverPrivate = {
      expr = failing {
        fileSystems."/var/lib/private/esplora-mutinynet" = {
          device = "/mnt/index/esplora";
          fsType = "none";
          options = [ "bind" ];
        };
      };
      expected = [ ];
    };
    testMonitoringAndRocksDbFlags = {
      expr =
        let
          settings.services.tender-stack.esplora.mutinynet = {
            bindAddress = "0.0.0.0";
            firewall.interfaces = [ "eth1" ];
            monitoringPort = 4224;
            dbBlockCacheMb = 128;
            dbWriteBufferSizeMb = 64;
            dbParallelism = 4;
            cacheIndexFilterBlocks = true;
            initialSyncBatchSize = 100;
          };
        in
        {
          failing = failing settings;
          ports = (configWith settings).networking.firewall.interfaces.eth1.allowedTCPPorts;
          args = args "mutinynet" settings;
        };
      expected = {
        failing = [ ];
        ports = [ 3003 ];
        args = [
          "--network=signet"
          "--jsonrpc-import"
          "--daemon-dir=/run/esplora-mutinynet"
          "--daemon-rpc-addr=127.0.0.1:38332"
          "--daemon-rpc-conn-max-age=20"
          "--db-dir=/var/lib/esplora-mutinynet/light"
          "--http-addr=0.0.0.0:3003"
          "--electrum-rpc-addr=127.0.0.1:0"
          "--monitoring-addr=127.0.0.1:4224"
          "--lightmode"
          "--db-block-cache-mb=128"
          "--db-write-buffer-size-mb=64"
          "--db-parallelism=4"
          "--cache-index-filter-blocks"
          "--initial-sync-batch-size=100"
        ];
      };
    };
    testMonitoringPortCollisions = {
      expr =
        let
          esploraMsgs =
            extra:
            map (a: a.message) (
              lib.filter (
                a: !a.assertion && lib.hasPrefix "services.tender-stack.esplora." a.message
              ) (configWith extra).assertions
            );
        in
        {
          sameNetworkPort = esploraMsgs {
            services.tender-stack.esplora.mutinynet.monitoringPort = 3003;
          };
          crossNetworkPort = esploraMsgs {
            services.tender-stack.esplora.mainnet.enable = true;
            services.tender-stack.esplora.mutinynet.monitoringPort = 3000;
          };
          crossNetworkMonitoring = esploraMsgs {
            services.tender-stack.esplora.mainnet = {
              enable = true;
              monitoringPort = 4224;
            };
            services.tender-stack.esplora.mutinynet.monitoringPort = 4224;
          };
          distinctMonitoring = esploraMsgs {
            services.tender-stack.esplora.mainnet = {
              enable = true;
              monitoringPort = 4224;
            };
            services.tender-stack.esplora.mutinynet.monitoringPort = 4225;
          };
        };
      expected = {
        sameNetworkPort = [
          "services.tender-stack.esplora.mutinynet.monitoringPort (3003) collides with services.tender-stack.esplora.mutinynet.port (3003): pick distinct ports."
        ];
        crossNetworkPort = [
          "services.tender-stack.esplora.mutinynet.monitoringPort (3000) collides with services.tender-stack.esplora.mainnet.port (3000): pick distinct ports."
        ];
        crossNetworkMonitoring = [
          "services.tender-stack.esplora.mainnet.monitoringPort (4224) collides with services.tender-stack.esplora.mutinynet.monitoringPort: pick distinct ports."
        ];
        distinctMonitoring = [ ];
      };
    };
    testMonitoringAndRocksDbTypes = {
      expr =
        let
          admits =
            attr: v:
            (builtins.tryEval (
              let
                x =
                  (configWith {
                    services.tender-stack.esplora.mutinynet.${attr} = v;
                  }).services.tender-stack.esplora.mutinynet.${attr};
              in
              builtins.deepSeq x x
            )).success;
        in
        {
          monitoringPort = map (admits "monitoringPort") [
            null
            1024
            65535
            0
            1023
            65536
          ];
          dbBlockCacheMb = map (admits "dbBlockCacheMb") [
            null
            1
            0
            (-1)
          ];
          dbWriteBufferSizeMb = map (admits "dbWriteBufferSizeMb") [
            null
            1
            0
          ];
          dbParallelism = map (admits "dbParallelism") [
            null
            1
            2147483647
            0
            2147483648
          ];
          initialSyncBatchSize = map (admits "initialSyncBatchSize") [
            null
            1
            0
          ];
        };
      expected = {
        monitoringPort = [
          true
          true
          true
          false
          false
          false
        ];
        dbBlockCacheMb = [
          true
          true
          false
          false
        ];
        dbWriteBufferSizeMb = [
          true
          true
          false
        ];
        dbParallelism = [
          true
          true
          true
          false
          false
        ];
        initialSyncBatchSize = [
          true
          true
          false
        ];
      };
    };
    testRemoteBitcoind = {
      expr =
        let
          settings = {
            services.tender-stack.bitcoind.mutinynet.prune = 550;
            services.tender-stack.esplora.mutinynet.bitcoind.remote = {
              address = "fd00::1";
              port = 38332;
              user = "esplora-remote";
              passwordFile = "/run/secrets/esplora-rpc-password";
            };
          };
          cfg = configWith settings;
          svc = cfg.systemd.services.esplora-mutinynet;
        in
        {
          failing = failing settings;
          localBitcoindEnabled = cfg.services.tender-stack.bitcoind.mutinynet.enable;
          inherit (svc) wants after;
          groups = svc.serviceConfig.SupplementaryGroups;
          credential = svc.serviceConfig.LoadCredential;
          hasRemoteRpcAddr = lib.elem "--daemon-rpc-addr=[fd00::1]:38332" (args "mutinynet" settings);
          hasRemoteCookie = lib.hasSuffix "-esplora-mutinynet-remote-cookie" (
            toString svc.serviceConfig.ExecStartPre
          );
        };
      expected = {
        failing = [ ];
        localBitcoindEnabled = false;
        wants = [ ];
        after = [ ];
        groups = [ ];
        credential = "rpc-password:/run/secrets/esplora-rpc-password";
        hasRemoteRpcAddr = true;
        hasRemoteCookie = true;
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
                    services.tender-stack.esplora.mutinynet.bitcoind.remote = {
                      address = "fd00::1";
                      port = 38332;
                      user = "esplora-remote";
                      passwordFile = "/run/secrets/esplora-rpc-password";
                    }
                    // overrides;
                  }).services.tender-stack.esplora.mutinynet.bitcoind.remote;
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
in
# electrs reads the cookie below a subdirectory named for any network but mainnet; read at build, not evaluation.
pkgs.runCommand "esplora-assertions" { } (
  if wrong == [ ] then
    ''
      link() {
        grep -qx "dir=\$RUNTIME_DIRECTORY$2" "$3"
        grep -qx "ln -sfn /run/bitcoind-$1/cookie \"\$dir/.cookie\"" "$3"
      }
      link mainnet "" ${(unit "mainnet" mainnet).ExecStartPre}
      link mutinynet /signet ${(unit "mutinynet" { }).ExecStartPre}
      link regtest /regtest ${(unit "regtest" regtest).ExecStartPre}
      link testnet4 /testnet4 ${(unit "testnet4" testnet4).ExecStartPre}
      link signet /signet ${(unit "signet" signet).ExecStartPre}
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
