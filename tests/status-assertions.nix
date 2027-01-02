# Spec: specs/deployment-and-bootstrap.md: what tender-stack status's manifest lists, evaluated without a VM, and that the built command reads it.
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

  cliPackages =
    config: lib.filter (p: lib.getName p == "tender-stack") config.environment.systemPackages;
  manifestFile = config: config.environment.etc."tender-stack/status.json".source;
  parsed = config: builtins.fromJSON (builtins.unsafeDiscardStringContext (manifestFile config).text);
  manifestOf = settings: parsed (configWith settings);

  backup = directory: {
    enable = true;
    inherit directory;
  };

  everythingConfig = configWith {
    services.tender-stack = {
      status.enable = true;
      fulcrum.mutinynet.enable = true;
      esplora.mutinynet = {
        enable = true;
        bindAddress = "0.0.0.0";
        firewall.managed = false;
      };
      vss-server.mutinynet = {
        enable = true;
        maxRequestBodySize = 4 * 1024 * 1024;
        backup = backup "/mnt/backup/vss";
      };
      rgs.mutinynet = {
        enable = true;
        backup = backup "/mnt/backup/rgs";
      };
      ldk-server.mutinynet.enable = true;
      proxy = {
        enable = true;
        acme.enable = false;
        vss.mutinynet = {
          enable = true;
          domain = "vss.example.test";
          sslCertificate = "/etc/ssl/certs/vss.crt";
          sslCertificateKey = "/run/secrets/vss.key";
        };
      };
    };
  };

  everything = parsed everythingConfig;

  unprunedRgsConfig = configWith {
    services.tender-stack = {
      status.enable = true;
      rgs.mutinynet = {
        enable = true;
        pruning.enable = false;
      };
    };
  };

  bare = manifestOf {
    services.tender-stack = {
      status.enable = true;
      rgs.mutinynet = {
        enable = true;
        http.enable = false;
      };
      vss-server.mutinynet.enable = true;
    };
  };

  services = map (lib.removeSuffix ".service");
  pairs =
    names:
    map (n: {
      service = "${n}.service";
      timer = "${n}.timer";
    }) names;

  wrong = lib.runTests {
    testEveryDaemon = {
      expr = services (map (d: d.unit) everything.daemons);
      expected = [
        "bitcoind-mutinynet"
        "esplora-mutinynet"
        "fulcrum-mutinynet"
        "vss-server-mutinynet"
        "vss-mutinynet-postgresql"
        "rgs-mutinynet"
        "rgs-mutinynet-postgresql"
        "rgs-mutinynet-http"
        "ldk-server-mutinynet"
        "nginx"
      ];
    };
    testEveryPair = {
      expr = everything.checks;
      expected = pairs [
        "vss-mutinynet-postgresql-backup"
        "vss-mutinynet-postgresql-backup-check"
        "rgs-mutinynet-postgresql-backup"
        "rgs-mutinynet-postgresql-backup-check"
        "rgs-mutinynet-freshness-check"
      ];
    };
    testAcmeProxyCertCheckWatched = {
      expr =
        (manifestOf {
          services.tender-stack = {
            status.enable = true;
            vss-server.mutinynet = {
              enable = true;
              maxRequestBodySize = 4 * 1024 * 1024;
            };
            proxy = {
              enable = true;
              acme = {
                enable = true;
                email = "ops@example.test";
                acceptTerms = true;
                dnsProvider = "cloudflare";
              };
              vss.mutinynet = {
                enable = true;
                domain = "vss.example.test";
              };
            };
          };
        }).checks;
      expected = pairs [ "tender-stack-proxy-cert-check" ];
    };
    testRelayAndRelayClientWatched = {
      expr =
        let
          relayManifest = manifestOf {
            services.tender-stack = {
              status.enable = true;
              relay = {
                enable = true;
                tunnels.origin = {
                  publicKey = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=";
                  address = "10.100.0.2";
                  sniNames = [ "esplora.example.test" ];
                };
              };
            };
          };
          clientManifest = manifestOf {
            services.tender-stack = {
              status.enable = true;
              relay-client = {
                enable = true;
                endpoint = "198.51.100.1:51820";
                serverPublicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
              };
            };
          };
        in
        {
          relayDaemons = services (map (d: d.unit) relayManifest.daemons);
          relayChecks = relayManifest.checks;
          relayHasIp = relayManifest.tools ? ip;
          relayWireguardAddrs = map (a: a.address) (lib.head relayManifest.wireguard_tunnels).addresses;
          clientDaemons = services (map (d: d.unit) clientManifest.daemons);
          clientChecks = clientManifest.checks;
          clientHasIp = clientManifest.tools ? ip;
          clientWireguardAddrs = map (a: a.address) (lib.head clientManifest.wireguard_tunnels).addresses;
          noRelayHasWireguard = everything ? wireguard_tunnels;
          noRelayHasIp = everything.tools ? ip;
        };
      expected = {
        relayDaemons = [
          "haproxy"
          "tender-stack-relay-wg"
        ];
        relayChecks = [ ];
        relayHasIp = true;
        relayWireguardAddrs = [
          "10.100.0.1"
          "10.100.0.2"
        ];
        clientDaemons = [ "tender-stack-relay-client-wg" ];
        clientChecks = pairs [ "tender-stack-relay-client-check" ];
        clientHasIp = true;
        clientWireguardAddrs = [
          "10.100.0.2"
          "10.100.0.1"
        ];
        noRelayHasWireguard = false;
        noRelayHasIp = false;
      };
    };
    testOptionalUnitsLeftOut = {
      expr = {
        daemons = services (map (d: d.unit) bare.daemons);
        inherit (bare) checks;
        backup = (lib.findFirst (d: d.kind or null == "vss-server") null bare.daemons).pgbackrest;
      };
      expected = {
        daemons = [
          "bitcoind-mutinynet"
          "vss-server-mutinynet"
          "vss-mutinynet-postgresql"
          "rgs-mutinynet"
          "rgs-mutinynet-postgresql"
        ];
        checks = pairs [ "rgs-mutinynet-freshness-check" ];
        backup = null;
      };
    };
    testWhatItAsks = {
      expr =
        lib.listToAttrs (
          lib.concatMap (
            d:
            map (key: lib.nameValuePair "${d.kind}.${key}" d.${key}) (
              lib.intersectLists [
                "cli"
                "url"
                "pgbackrest"
                "update_time"
                "max_age_secs"
                "snapshot_stats"
                "utxo_check_stats"
                "funding_coins"
              ] (lib.attrNames d)
            )
          ) (lib.filter (d: d ? kind) everything.daemons)
        )
        // {
          "rgs.hourly_max_age_secs" =
            (lib.findFirst (d: d.kind or null == "rgs") null
              (manifestOf {
                services.tender-stack = {
                  status.enable = true;
                  rgs.mutinynet = {
                    enable = true;
                    snapshotInterval = 3600;
                  };
                };
              }).daemons
            ).max_age_secs;
        };
      expected = {
        "bitcoind.cli" = "/run/current-system/sw/bin/bitcoin-cli-mutinynet";
        "esplora.url" = "http://127.0.0.1:${
          toString (configWith { }).services.tender-stack.esplora.mutinynet.port
        }";
        "vss-server.pgbackrest" = "/run/current-system/sw/bin/pgbackrest-vss-mutinynet-postgresql";
        "rgs.update_time" = "/var/lib/rgs-mutinynet/symlinks/update_time.txt";
        "rgs.max_age_secs" = 14400;
        "rgs.hourly_max_age_secs" = 7200;
        "rgs.snapshot_stats" = "/var/lib/rgs-mutinynet/symlinks/snapshot_stats.json";
        "rgs.utxo_check_stats" = "/var/lib/rgs-mutinynet/symlinks/utxo_check_stats.json";
        "ldk-server.cli" = "/run/current-system/sw/bin/ldk-server-cli-mutinynet";
        "ldk-server.funding_coins" = false;
      };
    };
    testFundingCoinsCapability = {
      expr =
        let
          m = manifestOf {
            services.tender-stack = {
              status.enable = true;
              ldk-server.regtest = {
                enable = true;
                lsps2 = {
                  enable = true;
                  openingFeePpm = 10000;
                  minOpeningFeeMsat = 0;
                  minPaymentSizeMsat = 1010102;
                  maxPaymentSizeMsat = 250000000;
                  overProvisioningPpm = 1000000;
                  requireTokenFile = "/run/secrets/lsps2-token";
                };
                utxoPool = {
                  enable = true;
                  targetUtxoSats = 500000;
                  maxFeeRateSatPerVb = 25;
                  interval = "2h";
                };
              };
            };
          };
          ldk = lib.findFirst (d: d.kind or null == "ldk-server") null m.daemons;
        in
        {
          inherit (ldk) funding_coins utxo_pool_status_file utxo_pool_interval_secs;
          inherit (m) checks;
          tokenRequired = (lib.head m.pairing).lsps2_token_required;
        };
      expected = {
        funding_coins = true;
        utxo_pool_status_file = "/var/lib/tender-stack-utxo-pool-regtest/last-run.json";
        utxo_pool_interval_secs = 7200;
        checks = pairs [ "tender-stack-utxo-pool-regtest" ];
        tokenRequired = true;
      };
    };
    testOffByDefault = {
      expr =
        let
          config = configWith { };
        in
        {
          manifest = config.environment.etc ? "tender-stack/status.json";
          packages = cliPackages config;
        };
      expected = {
        manifest = false;
        packages = [ ];
      };
    };
    testInstallsTenderStack = {
      expr = lib.length (cliPackages everythingConfig);
      expected = 1;
    };
    testProfileEnables = {
      expr =
        (configWith {
          services.tender-stack.profiles.walletBackend = {
            enable = true;
            network = "mutinynet";
          };
        }).services.tender-stack.status.enable;
      expected = true;
    };
    testPairingEndpoints = {
      expr =
        let
          ipv6AndAnnounced = manifestOf {
            services.tender-stack = {
              status.enable = true;
              esplora.mutinynet = {
                enable = true;
                bindAddress = "::1";
              };
              vss-server.mutinynet = {
                enable = true;
                bindAddress = "2001:db8::1";
                firewall.managed = false;
              };
              rgs.mutinynet = {
                enable = true;
                http.enable = false;
              };
              ldk-server.mutinynet = {
                enable = true;
                alias = "test-node";
                announcementAddresses = [ "[2001:db8::1]:39735" ];
              };
              proxy = {
                enable = true;
                acme.enable = false;
                esplora.regtest = {
                  enable = true;
                  domain = "esplora.example.test";
                  sslCertificate = "/etc/ssl/certs/esplora.crt";
                  sslCertificateKey = "/run/secrets/esplora.key";
                };
                rgs.mutinynet = {
                  enable = true;
                  domain = "rgs.example.test";
                  sslCertificate = "/etc/ssl/certs/rgs.crt";
                  sslCertificateKey = "/run/secrets/rgs.key";
                };
              };
              esplora.regtest.enable = true;
            };
          };
        in
        {
          inherit (everything) pairing;
          bare = bare.pairing;
          unprunedRgs = (parsed unprunedRgsConfig).pairing;
          ipv6AndAnnounced = ipv6AndAnnounced.pairing;
        };
      expected = {
        pairing = [
          {
            network = "mutinynet";
            esplora = "http://127.0.0.1:3003";
            vss = "https://vss.example.test/vss";
            rgs = "http://127.0.0.1:38011/snapshot/v2";
            rgs_pruned = "http://127.0.0.1:38011/snapshot/v2/pruned";
            lsp_address = "127.0.0.1:39735";
            lsps2_token_required = false;
          }
        ];
        bare = [
          {
            network = "mutinynet";
            esplora = null;
            vss = "http://127.0.0.1:38080/vss";
            rgs = null;
            rgs_pruned = null;
            lsp_address = null;
            lsps2_token_required = false;
          }
        ];
        unprunedRgs = [
          {
            network = "mutinynet";
            esplora = null;
            vss = null;
            rgs = "http://127.0.0.1:38011/snapshot/v2";
            rgs_pruned = null;
            lsp_address = null;
            lsps2_token_required = false;
          }
        ];
        ipv6AndAnnounced = [
          {
            network = "mutinynet";
            esplora = "http://[::1]:3003";
            vss = "http://[2001:db8::1]:38080/vss";
            rgs = "https://rgs.example.test/snapshot/v2";
            rgs_pruned = "https://rgs.example.test/snapshot/v2/pruned";
            lsp_address = "[2001:db8::1]:39735";
            lsps2_token_required = false;
          }
          {
            network = "regtest";
            esplora = "https://esplora.example.test";
            vss = null;
            rgs = null;
            rgs_pruned = null;
            lsp_address = null;
            lsps2_token_required = false;
          }
        ];
      };
    };
  };
in
if wrong != [ ] then
  throw "status assertions: ${lib.generators.toPretty { } wrong}"
else
  # No systemd runs here, so every unit is unhealthy: the report still lists each one.
  pkgs.runCommand "status-assertions" { nativeBuildInputs = [ pkgs.jq ]; } ''
    ${lib.getExe (lib.head (cliPackages everythingConfig))} status --json \
      --manifest ${manifestFile everythingConfig} > out
    jq -r '.units[].unit' out > units
    printf '%s\n' ${lib.escapeShellArgs (map (d: d.unit) everything.daemons)} | diff -u - units

    ${lib.getExe (lib.head (cliPackages everythingConfig))} status --pairing \
      --manifest ${manifestFile everythingConfig} > pairing.txt
    grep -qx 'ESPLORA_URL=http://127.0.0.1:3003' pairing.txt
    grep -qx 'VSS_URL=https://vss.example.test/vss' pairing.txt
    grep -qx 'RGS_URL=http://127.0.0.1:38011/snapshot/v2' pairing.txt
    grep -qx 'RGS_PRUNED_URL=http://127.0.0.1:38011/snapshot/v2/pruned' pairing.txt
    grep -qF '# Note: RGS_PRUNED_URL is the bounded stream' pairing.txt
    grep -qx 'LSP_ADDRESS=127.0.0.1:39735' pairing.txt

    ${lib.getExe (lib.head (cliPackages everythingConfig))} status --pairing --json \
      --manifest ${manifestFile everythingConfig} > pairing.json
    jq -e '.pairing[0].vss == "https://vss.example.test/vss" and .pairing[0].rgs == "http://127.0.0.1:38011/snapshot/v2" and .pairing[0].rgs_pruned == "http://127.0.0.1:38011/snapshot/v2/pruned" and .pairing[0].lsps2_token_required == false' pairing.json > /dev/null

    ${lib.getExe (lib.head (cliPackages unprunedRgsConfig))} status --pairing \
      --manifest ${manifestFile unprunedRgsConfig} > pairing-unpruned.txt
    grep -qx 'RGS_URL=http://127.0.0.1:38011/snapshot/v2' pairing-unpruned.txt
    if grep -qE 'RGS_PRUNED_URL=|# Note: RGS_PRUNED_URL' pairing-unpruned.txt; then
      echo "unpruned RGS pairing unexpectedly emitted RGS_PRUNED_URL" >&2
      exit 1
    fi

    ${lib.getExe (lib.head (cliPackages unprunedRgsConfig))} status --pairing --json \
      --manifest ${manifestFile unprunedRgsConfig} > pairing-unpruned.json
    jq -e '.pairing[0].rgs == "http://127.0.0.1:38011/snapshot/v2" and .pairing[0].rgs_pruned == null' pairing-unpruned.json > /dev/null
    touch $out
  ''
