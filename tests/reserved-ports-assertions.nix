# Spec: specs/architecture.md: automatic net.ipv4.ip_local_reserved_ports reservation, evaluated without a VM.
{
  pkgs,
  defaultModule,
  bitcoindModule,
  rgsModule,
  relayModule,
}:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  evalWith =
    module: settings:
    (evalNixos [
      module
      settings
      {
        system.stateVersion = lib.trivial.release;
        fileSystems."/" = {
          device = "nodev";
          fsType = "tmpfs";
        };
      }
    ]).config;

  eval = evalWith defaultModule;
  failing = cfg: map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
  reservedOf = cfg: cfg.boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" or null;

  wrong = lib.runTests {
    testOmittedWhenNoServicesEnabled = {
      expr = {
        hasKey = (eval { }).boot.kernel.sysctl ? "net.ipv4.ip_local_reserved_ports";
        failing = failing (eval { });
      };
      expected = {
        hasKey = false;
        failing = [ ];
      };
    };

    testBitcoindRpcAndP2pCollapsed = {
      expr = {
        rpcOnly = reservedOf (
          evalWith bitcoindModule {
            services.tender-stack.bitcoind.mutinynet.enable = true;
          }
        );
        rpcAndP2p = reservedOf (
          evalWith bitcoindModule {
            services.tender-stack.bitcoind.mutinynet = {
              enable = true;
              p2p.listen = true;
            };
          }
        );
      };
      expected = {
        rpcOnly = "38332";
        rpcAndP2p = "38332-38333";
      };
    };

    testStandaloneRgsAndHttpToggle = {
      expr = {
        withHttp = reservedOf (
          evalWith rgsModule {
            services.tender-stack.rgs.mutinynet.enable = true;
          }
        );
        withoutHttp = reservedOf (
          evalWith rgsModule {
            services.tender-stack.rgs.mutinynet = {
              enable = true;
              http.enable = false;
            };
          }
        );
      };
      expected = {
        withHttp = "38011,38332";
        withoutHttp = "38332";
      };
    };

    testStandaloneRelayAndTcpForwards = {
      expr = reservedOf (
        evalWith relayModule {
          services.tender-stack.relay = {
            enable = true;
            tunnel.port = 51820;
            tunnels.origin = {
              publicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 39735;
                  targetPort = 39735;
                }
                {
                  listenPort = 51821;
                  targetPort = 9735;
                }
              ];
            };
          };
        }
      );
      expected = "39735,51820-51821";
    };

    testSortedDeduplicatedAndCollapsedAcrossServices = {
      expr = reservedOf (eval {
        services.tender-stack = {
          esplora.mutinynet = {
            enable = true;
            monitoringPort = 3004;
          };
          fulcrum.mutinynet.enable = true;
          vss-server.mutinynet.enable = true;
          ldk-server.mutinynet.enable = true;
          rgs.mutinynet.enable = true;
          metrics = {
            enable = true;
            vmagent = {
              enable = true;
              remoteWrite.url = "https://metrics.example.test/api/v1/write";
            };
          };
          reservedPorts.extraPorts = [
            3003
            3005
            38081
          ];
        };
      });
      expected = "3003-3005,8429,9100,33536,38011,38080-38081,38332,39735,60001";
    };

    testPrivilegedPortsExcluded = {
      expr = {
        mixed = reservedOf (eval {
          services.tender-stack.esplora.regtest = {
            enable = true;
            port = 808;
          };
        });
        onlyPrivileged =
          (evalWith relayModule {
            services.tender-stack.relay = {
              enable = true;
              tunnel.port = 900;
            };
          }).boot.kernel.sysctl
            ? "net.ipv4.ip_local_reserved_ports";
      };
      expected = {
        mixed = "18443";
        onlyPrivileged = false;
      };
    };

    testDisableOptOutAndExtraPortsGuard = {
      expr =
        let
          disabled = eval {
            services.tender-stack = {
              bitcoind.mutinynet.enable = true;
              reservedPorts.enable = false;
            };
          };
          invalid = eval {
            services.tender-stack.reservedPorts = {
              enable = false;
              extraPorts = [ 9090 ];
            };
          };
        in
        {
          disabledHasKey = disabled.boot.kernel.sysctl ? "net.ipv4.ip_local_reserved_ports";
          disabledFailing = failing disabled;
          invalidFailing = failing invalid;
        };
      expected = {
        disabledHasKey = false;
        disabledFailing = [ ];
        invalidFailing = [
          "services.tender-stack.reservedPorts.extraPorts is set while services.tender-stack.reservedPorts.enable is false: enable services.tender-stack.reservedPorts or clear extraPorts."
        ];
      };
    };

    testHostSysctlOverrideWinsCleanly = {
      expr = reservedOf (eval {
        services.tender-stack.bitcoind.mutinynet.enable = true;
        boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports" = "40000-40010";
      });
      expected = "40000-40010";
    };

    testExtraPortsRejectsPrivilegedPort = {
      expr =
        (builtins.tryEval (
          reservedOf (eval {
            services.tender-stack.reservedPorts.extraPorts = [ 443 ];
          })
        )).success;
      expected = false;
    };

    testRegtestIncludesPayerAndForwarderPorts = {
      expr = reservedOf (eval {
        services.tender-stack.regtest.enable = true;
      });
      expected = "3002,13536-13537,18011,18080,18443,19735,23536-23537,29735";
    };
  };
in
if wrong != [ ] then
  throw "reserved-ports assertions: ${lib.generators.toPretty { } wrong}"
else
  pkgs.runCommand "reserved-ports-assertions" { } "touch $out"
