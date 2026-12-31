# Spec: specs/architecture.md: metrics' assertions and units, evaluated without a VM, and its binaries run on what Nix writes.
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

  base = extra: {
    imports = [ extra ];
    services.tender-stack = {
      status.enable = true;
      metrics.enable = true;
    };
  };

  url = "https://metrics.example.test/api/v1/write";

  withVmagent =
    vmagent:
    base {
      services.tender-stack.metrics.vmagent = {
        enable = true;
        remoteWrite.url = url;
      }
      // vmagent;
    };

  # The option named first by each failing services.tender-stack.metrics assertion; other messages may not evaluate while their assertions hold.
  failing =
    settings:
    map (a: lib.head (lib.splitString " " a.message)) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.metrics" a.message
      ) (configWith settings).assertions
    );

  storeFile = "${builtins.storeDir}/00000000000000000000000000000000-secret";

  rejects =
    path: value:
    !(builtins.tryEval (
      builtins.deepSeq (lib.getAttrFromPath path
        (configWith (
          base (
            lib.setAttrByPath (
              [
                "services"
                "tender-stack"
                "metrics"
              ]
              ++ path
            ) value
          )
        )).services.tender-stack.metrics
      ) true
    )).success;

  unit = name: config: config.systemd.services.${name}.serviceConfig;

  everything = configWith {
    services.tender-stack = {
      status.enable = true;
      esplora = {
        mutinynet.enable = true;
        regtest.enable = true;
      };
      vss-server.mutinynet.enable = true;
      metrics = {
        enable = true;
        vmagent = {
          enable = true;
          remoteWrite = {
            inherit url;
            bearerTokenFile = "/run/secrets/metrics-token";
          };
          externalLabels.environment = "test";
        };
      };
    };
  };

  basic = configWith (withVmagent {
    remoteWrite = {
      inherit url;
      basicAuth = {
        username = "writer";
        passwordFile = "/run/secrets/metrics-password";
      };
    };
  });

  off = configWith { services.tender-stack.status.enable = true; };

  nodeOnly = configWith (base { });

  helpers =
    config:
    lib.filter (lib.hasPrefix "tender-stack-") (
      map (d: d.unit)
        (builtins.fromJSON (
          builtins.unsafeDiscardStringContext config.environment.etc."tender-stack/status.json".source.text
        )).daemons
    );

  everyNetwork = lib.genAttrs [
    "mainnet"
    "mutinynet"
    "regtest"
    "signet"
    "testnet4"
  ];

  wrong = lib.runTests {
    testOffByDefault = {
      expr = {
        units = lib.filter (lib.hasPrefix "tender-stack-") (lib.attrNames off.systemd.services);
        helpers = helpers off;
      };
      expected = {
        units = [ ];
        helpers = [ ];
      };
    };
    testNeedsStatus = {
      expr = failing { services.tender-stack.metrics.enable = true; };
      expected = [ "services.tender-stack.metrics" ];
    };
    testDefaultsHold = {
      expr = failing (base { });
      expected = [ ];
    };
    testWideBindNeedsInterfaces = {
      expr = failing (base {
        services.tender-stack.metrics.nodeExporter.bind = "0.0.0.0";
      });
      expected = [ "services.tender-stack.metrics.nodeExporter.bind" ];
    };
    testWideBindNeedsFirewall = {
      expr = failing (base {
        networking.firewall.enable = false;
        services.tender-stack.metrics.nodeExporter = {
          bind = "::";
          firewall.interfaces = [ "lan" ];
        };
      });
      expected = [ "services.tender-stack.metrics.nodeExporter.bind" ];
    };
    testLoopbackRefusesInterfaces = {
      expr = failing (base {
        services.tender-stack.metrics.nodeExporter.firewall.interfaces = [ "lan" ];
      });
      expected = [ "services.tender-stack.metrics.nodeExporter.firewall.interfaces" ];
    };
    testUnmanagedRefusesInterfaces = {
      expr = failing (base {
        services.tender-stack.metrics.nodeExporter = {
          bind = "192.0.2.1";
          firewall = {
            managed = false;
            interfaces = [ "lan" ];
          };
        };
      });
      expected = [ "services.tender-stack.metrics.nodeExporter.firewall.interfaces" ];
    };
    testExternalFirewall = {
      expr = failing (base {
        services.tender-stack.metrics.nodeExporter = {
          bind = "0.0.0.0";
          firewall.managed = false;
        };
      });
      expected = [ ];
    };
    testOpensOnlyNamedInterfaces = {
      expr =
        let
          config = configWith (base {
            services.tender-stack.metrics.nodeExporter = {
              bind = "0.0.0.0";
              firewall.interfaces = [ "lan" ];
            };
          });
        in
        {
          lan = config.networking.firewall.interfaces.lan.allowedTCPPorts;
          everywhere = lib.elem 9100 config.networking.firewall.allowedTCPPorts;
        };
      expected = {
        lan = [ 9100 ];
        everywhere = false;
      };
    };
    testVmagentNeedsUrl = {
      expr = failing (base {
        services.tender-stack.metrics.vmagent.enable = true;
      });
      expected = [ "services.tender-stack.metrics.vmagent" ];
    };
    testBasicAuthNeedsBoth = {
      expr =
        map
          (
            basicAuth:
            failing (withVmagent {
              remoteWrite = { inherit url basicAuth; };
            })
          )
          [
            { username = "writer"; }
            { passwordFile = "/run/secrets/metrics-password"; }
          ];
      expected = lib.genList (_: [ "services.tender-stack.metrics.vmagent.remoteWrite.basicAuth" ]) 2;
    };
    testOneKindOfAuth = {
      expr = failing (withVmagent {
        remoteWrite = {
          inherit url;
          bearerTokenFile = "/run/secrets/metrics-token";
          basicAuth = {
            username = "writer";
            passwordFile = "/run/secrets/metrics-password";
          };
        };
      });
      expected = [ "services.tender-stack.metrics.vmagent.remoteWrite" ];
    };
    testLabelNames = {
      expr = failing (withVmagent {
        externalLabels."bad-name" = "x";
      });
      expected = [ "services.tender-stack.metrics.vmagent.externalLabels" ];
    };
    testTypes = {
      expr = {
        storeToken = rejects [ "vmagent" "remoteWrite" "bearerTokenFile" ] storeFile;
        storePassword = rejects [
          "vmagent"
          "remoteWrite"
          "basicAuth"
          "passwordFile"
        ] storeFile;
        userinfo = rejects [ "vmagent" "remoteWrite" "url" ] "https://u:p@metrics.example.test/";
        twoUrls = rejects [ "vmagent" "remoteWrite" "url" ] "${url},${url}";
        scheme = rejects [ "vmagent" "remoteWrite" "url" ] "metrics.example.test";
        zeroInterval = rejects [ "collectInterval" ] "0s";
        bareInterval = rejects [ "vmagent" "scrapeInterval" ] "60";
        diskUnit = rejects [ "vmagent" "maxDiskUsagePerUrl" ] "100";
        acceptsUrl = rejects [ "vmagent" "remoteWrite" "url" ] url;
      };
      expected = {
        storeToken = true;
        storePassword = true;
        userinfo = true;
        twoUrls = true;
        scheme = true;
        zeroInterval = true;
        bareInterval = true;
        diskUnit = true;
        acceptsUrl = false;
      };
    };
    testHelpers = {
      expr = {
        nodeOnly = helpers nodeOnly;
        everything = helpers everything;
      };
      expected = {
        nodeOnly = [ "tender-stack-node-exporter.service" ];
        everything = [
          "tender-stack-node-exporter.service"
          "tender-stack-vmagent.service"
        ];
      };
    };
    testMonitoringPorts = {
      expr =
        let
          ports = config: lib.mapAttrs (_: c: c.monitoringPort) config.services.tender-stack.esplora;
        in
        {
          on = ports (
            configWith (base {
              services.tender-stack.esplora = everyNetwork (_: {
                enable = true;
              });
            })
          );
          disabled = ports nodeOnly;
          metricsOff = ports (configWith {
            services.tender-stack.esplora.mutinynet.enable = true;
          });
          overridden =
            (ports (
              configWith (base {
                services.tender-stack.esplora.mutinynet = {
                  enable = true;
                  monitoringPort = 5000;
                };
              })
            )).mutinynet;
        };
      expected = {
        on = {
          mainnet = 4224;
          testnet4 = 4225;
          signet = 4226;
          mutinynet = 4227;
          regtest = 4228;
        };
        disabled = everyNetwork (_: null);
        metricsOff = everyNetwork (_: null);
        overridden = 5000;
      };
    };
    testCredentials = {
      expr = {
        bearer = (unit "tender-stack-vmagent" everything).LoadCredential;
        basic = (unit "tender-stack-vmagent" basic).LoadCredential;
      };
      expected = {
        bearer = [ "bearer_token:/run/secrets/metrics-token" ];
        basic = [ "basic_auth_password:/run/secrets/metrics-password" ];
      };
    };
    testNoVmagentByDefault = {
      expr = nodeOnly.systemd.services ? tender-stack-vmagent;
      expected = false;
    };
    testStateIsKeptFromBackups = {
      expr = lib.filter (lib.hasInfix "tender-stack-vmagent") everything.services.tender-stack.internal.stateDirectories;
      expected = [
        "/var/lib/tender-stack-vmagent"
        "/var/lib/private/tender-stack-vmagent"
      ];
    };
  };

  nodeExec = (unit "tender-stack-node-exporter" everything).ExecStart;
  vmagentExec = (unit "tender-stack-vmagent" everything).ExecStart;
  basicExec = (unit "tender-stack-vmagent" basic).ExecStart;
  collect = (unit "tender-stack-metrics-collect" everything).ExecStart;
  manifest = everything.environment.etc."tender-stack/status.json".source;
in
if wrong != [ ] then
  throw "metrics assertions: ${lib.generators.toPretty { } wrong}"
else
  pkgs.runCommand "metrics-assertions"
    {
      nativeBuildInputs = [
        pkgs.curl
        pkgs.jq
      ];
    }
    ''
      mkdir textfile data
      echo secret > secret
      sandboxed() {
        sed -e "s|/run/tender-stack-metrics|$PWD/textfile|g" -e "s|/var/lib/tender-stack-vmagent|$PWD/data|g" \
          -e "s|/run/credentials/tender-stack-vmagent.service/[a-z_]*|$PWD/secret|g"
      }

      sandboxed < ${collect} > collect
      TENDER_STACK_STATUS_MANIFEST=${manifest} bash collect
      grep -qx 'tender_stack_healthy 0' textfile/tender-stack.prom
      grep -q 'unit="tender-stack-node-exporter.service",kind="helper"' textfile/tender-stack.prom
      [ "$(stat -c %a textfile/tender-stack.prom)" = 644 ]
      [ "$(ls textfile)" = tender-stack.prom ]
      cp textfile/tender-stack.prom before
      if TENDER_STACK_STATUS_MANIFEST=/nonexistent bash collect; then exit 1; fi
      cmp before textfile/tender-stack.prom
      [ "$(ls textfile)" = tender-stack.prom ]

      eval "set -- $(echo ${lib.escapeShellArg nodeExec} | sandboxed)"
      # The build sandbox has no /sys, which the host collectors need.
      "$@" --collector.disable-defaults --collector.textfile 2> node.log &
      curl -sSf --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:9100/metrics > served || { cat node.log; exit 1; }
      grep -qx 'tender_stack_healthy 0' served
      grep -qx 'node_textfile_scrape_error 0' served
      kill %1

      for exec in ${lib.escapeShellArg vmagentExec} ${lib.escapeShellArg basicExec}; do
        eval "set -- $(echo "$exec" | sandboxed)"
        "$@" -promscrape.config.strictParse -promscrape.config.dryRun
      done

      config=$(grep -o '[^ "=]*-promscrape.yml' <<< ${lib.escapeShellArg vmagentExec})
      jq -c '[.global.external_labels, (.scrape_configs[] | [.job_name, [.static_configs[] | [.labels.network, .targets[0]]]])]' "$config" > got
      echo '[{"environment":"test"},["node",[[null,"127.0.0.1:9100"]]],["vss-server",[["mutinynet","127.0.0.1:${toString everything.services.tender-stack.vss-server.mutinynet.port}"]]],["esplora",[["mutinynet","127.0.0.1:4227"],["regtest","127.0.0.1:4228"]]]]' | diff - got
      touch $out
    ''
