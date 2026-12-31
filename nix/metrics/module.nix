# Spec: specs/architecture.md: metrics, node_exporter over tender-stack status's textfile and an optional vmagent that pushes them.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  inherit (lib)
    all
    attrNames
    concatLists
    filterAttrs
    getExe
    getExe'
    hasInfix
    mapAttrs
    mapAttrsToList
    match
    mkDefault
    mkEnableOption
    mkIf
    mkMerge
    mkOption
    optional
    optionalAttrs
    optionals
    types
    ;

  cfg = config.services.tender-stack.metrics;
  inherit (cfg) nodeExporter vmagent;
  inherit (vmagent) remoteWrite;
  inherit (remoteWrite) basicAuth bearerTokenFile;
  stack = config.services.tender-stack;
  address = import ../address.nix lib;
  listener = import ../listener.nix lib;
  hardening = import ../hardening.nix;

  textfileDir = "/run/tender-stack-metrics";
  textfile = "${textfileDir}/tender-stack.prom";
  credential = name: "/run/credentials/tender-stack-vmagent.service/${name}";

  # Clear of bitcoind's, electrs' API and Fulcrum's ports.
  monitoringPorts = {
    mainnet = 4224;
    testnet4 = 4225;
    signet = 4226;
    mutinynet = 4227;
    regtest = 4228;
  };

  enabled = service: filterAttrs (_: c: c.enable) stack.${service};

  durationType = types.strMatching "[1-9][0-9]*(s|m|h)";

  secretFileType =
    types.addCheck (types.pathWith {
      inStore = false;
      absolute = true;
    }) (p: !hasInfix "%" (toString p))
    // {
      description = "absolute path outside /nix/store without '%'";
    };

  collect = pkgs.writeShellScript "tender-stack-metrics-collect" ''
    set -euo pipefail
    export HOME=/var/empty
    trap 'rm -f ${textfile}.tmp' EXIT
    ${getExe stack.internal.packages.tender-stack} status --prometheus > ${textfile}.tmp
    chmod 0644 ${textfile}.tmp
    mv -f ${textfile}.tmp ${textfile}
  '';

  target = network: address: {
    targets = [ address ];
    labels = { inherit network; };
  };

  job = name: targets: {
    job_name = name;
    static_configs = targets;
  };

  esploraTargets = concatLists (
    mapAttrsToList (
      net: c: optional (c.monitoringPort != null) (target net "127.0.0.1:${toString c.monitoringPort}")
    ) (enabled "esplora")
  );

  vssTargets = mapAttrsToList (net: c: target net (address.localTarget c)) (enabled "vss-server");

  scrapeConfig = pkgs.writeText "promscrape.yml" (
    builtins.toJSON {
      global = {
        scrape_interval = vmagent.scrapeInterval;
        external_labels = vmagent.externalLabels;
      };
      scrape_configs = [
        (job "node" [
          {
            targets = [
              (address.localTarget {
                bindAddress = nodeExporter.bind;
                inherit (nodeExporter) port;
              })
            ];
          }
        ])
      ]
      ++ optional (vssTargets != [ ]) (job "vss-server" vssTargets)
      ++ optional (esploraTargets != [ ]) (job "esplora" esploraTargets);
    }
  );

  vmagentArgs = [
    (getExe' pkgs.victoriametrics "vmagent")
    "-promscrape.config=${scrapeConfig}"
    "-httpListenAddr=127.0.0.1:${toString vmagent.listenPort}"
    "-remoteWrite.tmpDataPath=/var/lib/tender-stack-vmagent"
    "-remoteWrite.maxDiskUsagePerURL=${vmagent.maxDiskUsagePerUrl}"
  ]
  ++ optional (remoteWrite.url != null) "-remoteWrite.url=${remoteWrite.url}"
  ++ optional (bearerTokenFile != null) "-remoteWrite.bearerTokenFile=${credential "bearer_token"}"
  ++ optionals (basicAuth.username != null && basicAuth.passwordFile != null) [
    "-remoteWrite.basicAuth.username=${basicAuth.username}"
    "-remoteWrite.basicAuth.passwordFile=${credential "basic_auth_password"}"
  ];

  credentials =
    optional (bearerTokenFile != null) "bearer_token:${toString bearerTokenFile}"
    ++ optional (
      basicAuth.passwordFile != null
    ) "basic_auth_password:${toString basicAuth.passwordFile}";

  loopback = address.isLoopback nodeExporter.bind;
in
{
  imports = [ ../backups.nix ];

  options.services.tender-stack.metrics = {
    enable = mkEnableOption "Prometheus metrics: a node_exporter that serves host metrics and `tender-stack status --prometheus`";

    collectInterval = mkOption {
      type = durationType;
      default = "60s";
      description = "How often `tender-stack status --prometheus` is written for node_exporter's textfile collector, as `<n>s`, `<n>m` or `<n>h`.";
    };

    nodeExporter = {
      bind = mkOption {
        type = address.ipType;
        default = "127.0.0.1";
        description = "IPv4 or IPv6 address node_exporter listens on, plain HTTP without authentication.";
      };

      port = mkOption {
        type = types.port;
        default = 9100;
        description = "Port node_exporter serves `/metrics` on.";
      };

      firewall = {
        managed = mkOption {
          type = types.bool;
          default = true;
          description = "Whether this module manages firewall rules through `networking.firewall`. Set to `false` only when an external firewall or security group filters the port.";
        };

        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "eth0" ];
          description = "Interfaces whose firewall admits `port`. The metrics include balances and have no auth, so these are their gatekeeper.";
        };
      };
    };

    vmagent = {
      enable = mkEnableOption "vmagent, which scrapes this host's exporters and pushes to a remote write endpoint";

      remoteWrite = {
        url = mkOption {
          # vmagent splits its array flags on commas; userinfo would put a password in the store.
          type = types.nullOr (types.strMatching "https?://[^[:space:],/@]+(/[^[:space:],]*)?");
          default = null;
          example = "https://metrics.example.test/api/v1/write";
          description = "Prometheus remote write endpoint, without userinfo or commas. It is written to the world-readable store, so it must hold no secret.";
        };

        bearerTokenFile = mkOption {
          type = types.nullOr secretFileType;
          default = null;
          example = "/run/secrets/metrics-token";
          description = "Path outside `/nix/store` to the bearer token sent with each write, loaded through `LoadCredential=`.";
        };

        basicAuth = {
          username = mkOption {
            type = types.nullOr (types.strMatching "[A-Za-z0-9._@+-]+");
            default = null;
            description = "Basic auth username sent with each write.";
          };

          passwordFile = mkOption {
            type = types.nullOr secretFileType;
            default = null;
            example = "/run/secrets/metrics-password";
            description = "Path outside `/nix/store` to the basic auth password, loaded through `LoadCredential=`.";
          };
        };
      };

      maxDiskUsagePerUrl = mkOption {
        type = types.strMatching "[1-9][0-9]*(KB|MB|GB|TB|KiB|MiB|GiB|TiB)";
        default = "100MB";
        description = "Bound on samples buffered on disk while the endpoint is unreachable, oldest dropped first. vmagent raises any value below 512 MiB (536871040 bytes) to that.";
      };

      scrapeInterval = mkOption {
        type = durationType;
        default = "60s";
        description = "How often vmagent scrapes each target.";
      };

      externalLabels = mkOption {
        type = types.attrsOf types.str;
        default = { };
        example = {
          environment = "staging";
        };
        description = "Labels added to every series vmagent writes. They reach the remote endpoint and the store.";
      };

      listenPort = mkOption {
        type = types.port;
        default = 8429;
        description = "Loopback port of vmagent's own HTTP pages. Never opened in the firewall.";
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      services.tender-stack.esplora = mapAttrs (net: port: {
        monitoringPort = mkIf stack.esplora.${net}.enable (mkDefault port);
      }) monitoringPorts;

      systemd = {
        tmpfiles.rules = [ "d ${textfileDir} 0755 root root -" ];

        services.tender-stack-node-exporter = {
          description = "Prometheus node_exporter with tender-stack status's metrics";
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = hardening // {
            ExecStart = utils.escapeSystemdExecArgs [
              (getExe pkgs.prometheus-node-exporter)
              "--web.listen-address=${address.formatHostPort nodeExporter.bind nodeExporter.port}"
              "--collector.textfile.directory=${textfileDir}"
              # adjtimex is in @clock, which ~@privileged kills.
              "--no-collector.timex"
            ];
            DynamicUser = true;
            Restart = "on-failure";
            RestartSec = "5s";
            # Host metrics are read from /proc's non-process files.
            ProcSubset = "all";
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
              # netdev queries the kernel over netlink.
              "AF_NETLINK"
            ];
          };
        };

        # Root, because tender-stack status's wrappers drop to each service's user.
        services.tender-stack-metrics-collect = {
          description = "Write tender-stack status's metrics for node_exporter";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = collect;
            TimeoutStartSec = "60s";
            PrivateTmp = true;
            ProtectHome = true;
            ProtectSystem = "full";
          };
        };

        timers.tender-stack-metrics-collect = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnActiveSec = "0";
            OnUnitActiveSec = cfg.collectInterval;
            AccuracySec = "1s";
          };
        };
      };

      networking.firewall.interfaces = listener.rules nodeExporter;

      assertions = [
        {
          assertion = stack.status.enable;
          message = "services.tender-stack.metrics requires tender-stack status: set services.tender-stack.status.enable = true.";
        }
        {
          assertion = loopback || !nodeExporter.firewall.managed || nodeExporter.firewall.interfaces != [ ];
          message = "services.tender-stack.metrics.nodeExporter.bind is beyond loopback with no interface admitted: set services.tender-stack.metrics.nodeExporter.firewall.interfaces, or set firewall.managed = false if an external firewall filters the port.";
        }
        {
          assertion = nodeExporter.firewall.interfaces == [ ] || !loopback;
          message = "services.tender-stack.metrics.nodeExporter.firewall.interfaces opens a port node_exporter does not listen on: set services.tender-stack.metrics.nodeExporter.bind to an address those interfaces reach, or clear interfaces.";
        }
        {
          assertion = loopback || !nodeExporter.firewall.managed || config.networking.firewall.enable;
          message = "services.tender-stack.metrics.nodeExporter.bind is beyond loopback while networking.firewall.enable is off: enable the firewall, set services.tender-stack.metrics.nodeExporter.firewall.managed = false if an external firewall filters the port, or bind to loopback.";
        }
        {
          assertion = nodeExporter.firewall.managed || nodeExporter.firewall.interfaces == [ ];
          message = "services.tender-stack.metrics.nodeExporter.firewall.interfaces cannot be set while firewall.managed is false: clear interfaces or set services.tender-stack.metrics.nodeExporter.firewall.managed = true.";
        }
      ];
    }

    (mkIf vmagent.enable {
      systemd.services.tender-stack-vmagent = {
        description = "vmagent, scraping this host and writing to a remote endpoint";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        unitConfig.RequiresMountsFor = [ "/var/lib/private/tender-stack-vmagent" ];
        serviceConfig =
          hardening
          // {
            ExecStart = utils.escapeSystemdExecArgs vmagentArgs;
            DynamicUser = true;
            StateDirectory = "tender-stack-vmagent";
            StateDirectoryMode = "0700";
            Restart = "on-failure";
            RestartSec = "5s";
            PrivateUsers = true;
            RestrictAddressFamilies = [
              "AF_INET"
              "AF_INET6"
            ];
          }
          // optionalAttrs (credentials != [ ]) { LoadCredential = credentials; };
      };

      services.tender-stack.internal.stateDirectories = [
        "/var/lib/tender-stack-vmagent"
        "/var/lib/private/tender-stack-vmagent"
      ];

      assertions = [
        {
          assertion = remoteWrite.url != null;
          message = "services.tender-stack.metrics.vmagent needs somewhere to write: set services.tender-stack.metrics.vmagent.remoteWrite.url.";
        }
        {
          assertion = (basicAuth.username == null) == (basicAuth.passwordFile == null);
          message = "services.tender-stack.metrics.vmagent.remoteWrite.basicAuth needs both username and passwordFile: set both or neither.";
        }
        {
          assertion =
            bearerTokenFile == null || (basicAuth.username == null && basicAuth.passwordFile == null);
          message = "services.tender-stack.metrics.vmagent.remoteWrite takes one kind of auth: unset bearerTokenFile or basicAuth.";
        }
        {
          assertion = all (n: match "[a-zA-Z_][a-zA-Z0-9_]*" n != null) (attrNames vmagent.externalLabels);
          message = "services.tender-stack.metrics.vmagent.externalLabels has an invalid label name: each must match [a-zA-Z_][a-zA-Z0-9_]*.";
        }
      ];
    })
  ]);
}
