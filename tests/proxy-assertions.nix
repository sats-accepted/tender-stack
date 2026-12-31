# Spec: specs/architecture.md: proxy module assertions, ACME modes, secret-path checks, and nginx unit wiring, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  baseConfig = settings: {
    imports = [ settings ];
    system.stateVersion = lib.trivial.release;
    fileSystems."/" = {
      device = "nodev";
      fsType = "tmpfs";
    };
  };

  eval =
    settings:
    (evalNixos [
      (baseConfig settings)
      module
    ]).config;

  failing =
    settings:
    map (a: a.message) (
      lib.filter (
        a: !a.assertion && lib.hasPrefix "services.tender-stack.proxy" a.message
      ) (eval settings).assertions
    );

  admits =
    path: settings:
    (builtins.tryEval (
      let
        v = lib.attrByPath path (throw "missing path") (eval settings);
      in
      builtins.deepSeq v v
    )).success;

  customCerts = kind: {
    ${kind}.regtest = {
      enable = true;
      domain = "${kind}.example.test";
      sslCertificate = "/etc/ssl/certs/${kind}.crt";
      sslCertificateKey = "/run/secrets/${kind}.key";
    };
  };

  vssBackend = {
    services.tender-stack.vss-server.regtest = {
      enable = true;
      maxRequestBodySize = 4 * 1024 * 1024;
    };
  };

  esploraBackend = {
    services.tender-stack.esplora.regtest.enable = true;
  };

  rgsDirectBackend = {
    services.tender-stack.rgs.regtest = {
      enable = true;
      http.enable = false;
      peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
    };
  };

  rgsHttpBackend = {
    services.tender-stack.rgs.regtest = {
      enable = true;
      http.enable = true;
      peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
    };
  };

  http01Cfg = eval {
    imports = [
      vssBackend
      esploraBackend
    ];
    services.tender-stack.proxy = {
      enable = true;
      bindAddresses = [ "192.0.2.10" ];
      acme = {
        enable = true;
        email = "ops@example.test";
        acceptTerms = true;
      };
      vss.regtest = {
        enable = true;
        domain = "vss.example.test";
      };
      esplora.regtest = {
        enable = true;
        domain = "esplora.example.test";
      };
    };
  };

  dns01Cfg = eval {
    imports = [ vssBackend ];
    services.tender-stack.proxy = {
      enable = true;
      acme = {
        enable = true;
        email = "ops@example.test";
        acceptTerms = true;
        dnsProvider = "cloudflare";
        environmentFile = "/run/secrets/acme-env";
      };
      vss.regtest = {
        enable = true;
        domain = "vss.example.test";
      };
    };
  };

  customDirectRgsCfg = eval {
    imports = [
      vssBackend
      rgsDirectBackend
    ];
    services.tender-stack.proxy = {
      enable = true;
      bindAddresses = [ "192.0.2.10" ];
      acme.enable = false;
    }
    // customCerts "vss"
    // customCerts "rgs";
  };

  customHttpRgsCfg = eval {
    imports = [ rgsHttpBackend ];
    services.tender-stack.proxy = {
      enable = true;
      bindAddresses = [ "0.0.0.0" ];
      acme.enable = false;
    }
    // customCerts "rgs";
  };

  recommendedProxyCfg = eval {
    imports = [
      vssBackend
      esploraBackend
      rgsHttpBackend
    ];
    services.nginx.recommendedProxySettings = true;
    services.tender-stack.proxy = {
      enable = true;
      acme.enable = false;
    }
    // customCerts "vss"
    // customCerts "esplora"
    // customCerts "rgs";
  };

  recommendedProxyExecStart = recommendedProxyCfg.systemd.services.nginx.serviceConfig.ExecStart;

  hasWaitPre =
    cfg:
    let
      pres = map toString (lib.toList (cfg.systemd.services.nginx.serviceConfig.ExecStartPre or [ ]));
    in
    {
      count = builtins.length pres;
      firstIsWait =
        pres != [ ]
        && lib.hasInfix "proxy-await-binds" (builtins.unsafeDiscardStringContext (lib.head pres));
    };

  wrong = lib.runTests {
    testHttp01AcmeClean = {
      expr = {
        proxyFails = lib.filter (a: !a.assertion) http01Cfg.assertions;
        hasChallenge =
          http01Cfg.services.nginx.virtualHosts."vss.example.test-http".locations
            ? "^~ /.well-known/acme-challenge/";
        httpRedirect = http01Cfg.services.tender-stack.proxy.httpRedirect;
      };
      expected = {
        proxyFails = [ ];
        hasChallenge = true;
        httpRedirect = true;
      };
    };
    testDns01AcmeClean = {
      expr = {
        proxyFails = lib.filter (a: !a.assertion) dns01Cfg.assertions;
        acmeRoot = dns01Cfg.services.nginx.virtualHosts."vss.example.test".acmeRoot;
        webroot = dns01Cfg.security.acme.certs."vss.example.test".webroot;
        dnsProvider = dns01Cfg.security.acme.certs."vss.example.test".dnsProvider;
        httpRedirect = dns01Cfg.services.tender-stack.proxy.httpRedirect;
      };
      expected = {
        proxyFails = [ ];
        acmeRoot = null;
        webroot = null;
        dnsProvider = "cloudflare";
        httpRedirect = false;
      };
    };
    testRgsOmitsTestnet4 = {
      expr =
        (evalNixos [
          (baseConfig { })
          module
        ]).options.services.tender-stack.proxy.rgs
          ? testnet4;
      expected = false;
    };
    testNoVhostsFails = {
      expr = failing {
        services.tender-stack.proxy = {
          enable = true;
          acme.enable = false;
        };
      };
      expected = [
        "services.tender-stack.proxy.enable is true, but no vhosts are enabled under services.tender-stack.proxy.{vss,esplora,rgs}."
      ];
    };
    testDuplicateDomainCaseInsensitive = {
      expr = failing {
        imports = [
          vssBackend
          esploraBackend
        ];
        services.tender-stack.proxy = {
          enable = true;
          acme.enable = false;
          vss.regtest = {
            enable = true;
            domain = "VSS.Example.Test";
            sslCertificate = "/etc/ssl/certs/a.crt";
            sslCertificateKey = "/run/secrets/a.key";
          };
          esplora.regtest = {
            enable = true;
            domain = "vss.example.test";
            sslCertificate = "/etc/ssl/certs/b.crt";
            sslCertificateKey = "/run/secrets/b.key";
          };
        };
      };
      expected = [
        "services.tender-stack.proxy domains must be unique (case-insensitive): duplicate vss.example.test."
      ];
    };
    testDisabledBackendFails = {
      expr = failing {
        services.tender-stack.proxy = {
          enable = true;
          acme.enable = false;
        }
        // customCerts "esplora";
      };
      expected = [
        "services.tender-stack.proxy.esplora.regtest requires its backend service to be enabled: set services.tender-stack.esplora.regtest.enable = true."
      ];
    };
    testNonLoopbackBackendRequiresOptIn = {
      expr = {
        blocked = failing {
          services.tender-stack.esplora.regtest = {
            enable = true;
            bindAddress = "192.0.2.20";
          };
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
          }
          // customCerts "esplora";
        };
        allowed = failing {
          services.tender-stack.esplora.regtest = {
            enable = true;
            bindAddress = "192.0.2.20";
          };
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
            esplora.regtest = {
              enable = true;
              domain = "esplora.example.test";
              allowNonLoopbackBackend = true;
              sslCertificate = "/etc/ssl/certs/e.crt";
              sslCertificateKey = "/run/secrets/e.key";
            };
          };
        };
      };
      expected = {
        blocked = [
          "services.tender-stack.proxy.esplora.regtest targets non-loopback backend 192.0.2.20: bind it to loopback or set services.tender-stack.proxy.esplora.regtest.allowNonLoopbackBackend = true."
        ];
        allowed = [ ];
      };
    };
    testVssRequiresMaxRequestBodySize = {
      expr = failing {
        services.tender-stack.vss-server.regtest.enable = true;
        services.tender-stack.proxy = {
          enable = true;
          acme.enable = false;
        }
        // customCerts "vss";
      };
      expected = [
        "services.tender-stack.proxy.vss.regtest requires services.tender-stack.vss-server.regtest.maxRequestBodySize to be set so nginx mirrors a finite client_max_body_size."
      ];
    };
    testAcmeRequirementsAndMutualExclusion = {
      expr = {
        missingEmailTerms = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
        acmeWithCustomCerts = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
            };
          }
          // customCerts "vss";
        };
        noAcmeMissingCerts = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
        mismatchedCertKey = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
              sslCertificate = "/etc/ssl/certs/vss.crt";
            };
          };
        };
        http01Loopback = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
            };
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
        http01NoRedirect = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            httpRedirect = false;
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
            };
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
        envFileWithoutDnsProvider = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
              environmentFile = "/run/secrets/acme-env";
            };
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
      };
      expected = {
        missingEmailTerms = [
          "services.tender-stack.proxy.acme.enable requires both services.tender-stack.proxy.acme.email and services.tender-stack.proxy.acme.acceptTerms = true."
        ];
        acmeWithCustomCerts = [
          "services.tender-stack.proxy.vss.regtest sets sslCertificate/sslCertificateKey while services.tender-stack.proxy.acme.enable is true: use ACME or custom certificates, not both."
        ];
        noAcmeMissingCerts = [
          "services.tender-stack.proxy.vss.regtest requires both sslCertificate and sslCertificateKey when services.tender-stack.proxy.acme.enable is false."
        ];
        mismatchedCertKey = [
          "services.tender-stack.proxy.vss.regtest.sslCertificate and services.tender-stack.proxy.vss.regtest.sslCertificateKey must both be set or both be null."
          "services.tender-stack.proxy.vss.regtest requires both sslCertificate and sslCertificateKey when services.tender-stack.proxy.acme.enable is false."
        ];
        http01Loopback = [
          "services.tender-stack.proxy HTTP-01 ACME requires at least one non-loopback address in services.tender-stack.proxy.bindAddresses."
        ];
        http01NoRedirect = [
          "services.tender-stack.proxy HTTP-01 ACME requires services.tender-stack.proxy.httpRedirect = true to serve /.well-known/acme-challenge/ on port 80."
        ];
        envFileWithoutDnsProvider = [
          "services.tender-stack.proxy.acme.environmentFile requires services.tender-stack.proxy.acme.dnsProvider to be set."
        ];
      };
    };
    testAcceptTermsNoConflict = {
      expr = {
        acmeDisabled = failing {
          imports = [ vssBackend ];
          security.acme.acceptTerms = true;
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
          }
          // customCerts "vss";
        };
        acmeEnabledProxyFalse = failing {
          imports = [ vssBackend ];
          security.acme.acceptTerms = true;
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = false;
            };
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
      };
      expected = {
        acmeDisabled = [ ];
        acmeEnabledProxyFalse = [
          "services.tender-stack.proxy.acme.enable requires both services.tender-stack.proxy.acme.email and services.tender-stack.proxy.acme.acceptTerms = true."
        ];
      };
    };
    testRecommendedProxySettingsFalse = {
      expr = {
        vss =
          recommendedProxyCfg.services.nginx.virtualHosts."vss.example.test".locations."~ ^/vss/(getObject|putObjects|deleteObject|listKeyVersions|getLease|acquireLease|renewLease|releaseLease)$".recommendedProxySettings;
        esplora =
          recommendedProxyCfg.services.nginx.virtualHosts."esplora.example.test".locations."/".recommendedProxySettings;
        rgs =
          recommendedProxyCfg.services.nginx.virtualHosts."rgs.example.test".locations."~ ^/snapshot/v2/(?<ts>[0-9]+)$".recommendedProxySettings;
      };
      expected = {
        vss = false;
        esplora = false;
        rgs = false;
      };
    };
    testFirewallInvariants = {
      expr = {
        ifaceOnLoopback = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
            firewall.interfaces = [ "eth1" ];
          }
          // customCerts "vss";
        };
        beyondLoopbackNoFirewall = failing {
          imports = [ vssBackend ];
          networking.firewall.enable = false;
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            acme.enable = false;
          }
          // customCerts "vss";
        };
        unmanagedWithInterfaces = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "192.0.2.10" ];
            acme.enable = false;
            firewall = {
              managed = false;
              interfaces = [ "eth1" ];
            };
          }
          // customCerts "vss";
        };
      };
      expected = {
        ifaceOnLoopback = [
          "services.tender-stack.proxy.firewall.interfaces names interfaces, but bindAddresses contains only loopback addresses: add a non-loopback address to services.tender-stack.proxy.bindAddresses or clear services.tender-stack.proxy.firewall.interfaces."
        ];
        beyondLoopbackNoFirewall = [
          "services.tender-stack.proxy.bindAddresses binds beyond loopback with firewall.managed enabled, but networking.firewall.enable is false: enable networking.firewall, set services.tender-stack.proxy.firewall.managed = false if an external firewall filters it, or bind to loopback."
        ];
        unmanagedWithInterfaces = [
          "services.tender-stack.proxy.firewall.interfaces names interfaces while firewall.managed is false: clear interfaces or enable firewall.managed."
        ];
      };
    };
    testFirewallPortsAndWildcardCollapse = {
      expr =
        let
          httpsOnly = eval {
            imports = [ vssBackend ];
            services.tender-stack.proxy = {
              enable = true;
              acme.enable = false;
              httpRedirect = false;
              bindAddresses = [
                "0.0.0.0"
                "192.0.2.1"
                "::"
                "::1"
              ];
              firewall.interfaces = [ "eth1" ];
            }
            // customCerts "vss";
          };
          withRedirect = eval {
            imports = [ vssBackend ];
            services.tender-stack.proxy = {
              enable = true;
              acme.enable = false;
              httpRedirect = true;
              bindAddresses = [ "0.0.0.0" ];
              firewall.interfaces = [ "eth1" ];
            }
            // customCerts "vss";
          };
        in
        {
          httpsOnlyPorts = httpsOnly.networking.firewall.interfaces.eth1.allowedTCPPorts;
          withRedirectPorts = withRedirect.networking.firewall.interfaces.eth1.allowedTCPPorts;
          collapsedListen = map (l: {
            inherit (l) addr port ssl;
          }) httpsOnly.services.nginx.virtualHosts."vss.example.test".listen;
          collapsedWait = hasWaitPre httpsOnly;
        };
      expected = {
        httpsOnlyPorts = [ 443 ];
        withRedirectPorts = [
          80
          443
        ];
        collapsedListen = [
          {
            addr = "0.0.0.0";
            port = 443;
            ssl = true;
          }
          {
            addr = "[::]";
            port = 443;
            ssl = true;
          }
        ];
        collapsedWait = {
          count = 1;
          firstIsWait = false;
        };
      };
    };
    testSecretPathsRejected = {
      expr = [
        (admits [ "services" "tender-stack" "proxy" "acme" "environmentFile" ] {
          services.tender-stack.proxy.acme.environmentFile = "/run/secrets/acme-env";
        })
        (admits [ "services" "tender-stack" "proxy" "acme" "environmentFile" ] {
          services.tender-stack.proxy.acme.environmentFile = builtins.toFile "env" "x";
        })
        (admits [ "services" "tender-stack" "proxy" "acme" "environmentFile" ] {
          services.tender-stack.proxy.acme.environmentFile = "/run/secrets/%i-acme";
        })
        (admits [ "services" "tender-stack" "proxy" "vss" "regtest" "sslCertificate" ] {
          services.tender-stack.proxy.vss.regtest.sslCertificate = "/etc/ssl/certs/vss.crt";
        })
        (admits [ "services" "tender-stack" "proxy" "vss" "regtest" "sslCertificate" ] {
          services.tender-stack.proxy.vss.regtest.sslCertificate = builtins.toFile "crt" "x";
        })
        (admits [ "services" "tender-stack" "proxy" "vss" "regtest" "sslCertificate" ] {
          services.tender-stack.proxy.vss.regtest.sslCertificate = "/etc/ssl/%i.crt";
        })
        (admits [ "services" "tender-stack" "proxy" "vss" "regtest" "sslCertificateKey" ] {
          services.tender-stack.proxy.vss.regtest.sslCertificateKey = "/run/secrets/vss.key";
        })
        (admits [ "services" "tender-stack" "proxy" "vss" "regtest" "sslCertificateKey" ] {
          services.tender-stack.proxy.vss.regtest.sslCertificateKey = builtins.toFile "key" "x";
        })
        (admits [ "services" "tender-stack" "proxy" "vss" "regtest" "sslCertificateKey" ] {
          services.tender-stack.proxy.vss.regtest.sslCertificateKey = "/run/secrets/%h.key";
        })
      ];
      expected = [
        true
        false
        false
        true
        false
        false
        true
        false
        false
      ];
    };
    testVssRateLimitDefaults = {
      expr = {
        inherit (recommendedProxyCfg.services.tender-stack.proxy.vss.regtest)
          rateLimit
          burst
          connLimit
          ;
      };
      expected = {
        rateLimit = "10r/s";
        burst = 80;
        connLimit = 20;
      };
    };
    testUnitWiring = {
      expr = {
        directRgsGroups = customDirectRgsCfg.systemd.services.nginx.serviceConfig.SupplementaryGroups;
        httpRgsHasGroups = customHttpRgsCfg.systemd.services.nginx.serviceConfig ? SupplementaryGroups;
        creds = customDirectRgsCfg.systemd.services.nginx.serviceConfig.LoadCredential;
        refreshOnReload = customDirectRgsCfg.systemd.services.nginx.serviceConfig.RefreshOnReload;
        acmeHasRefreshOnReload = dns01Cfg.systemd.services.nginx.serviceConfig ? RefreshOnReload;
        waitExplicit = hasWaitPre customDirectRgsCfg;
        waitWildcard = hasWaitPre customHttpRgsCfg;
        waitLoopback = hasWaitPre dns01Cfg;
      };
      expected = {
        directRgsGroups = [ "rgs-regtest" ];
        httpRgsHasGroups = false;
        creds = [
          "tls-key-vss_regtest:/run/secrets/vss.key"
          "tls-key-rgs_regtest:/run/secrets/rgs.key"
        ];
        refreshOnReload = "extensions credentials";
        acmeHasRefreshOnReload = false;
        waitExplicit = {
          count = 2;
          firstIsWait = true;
        };
        waitWildcard = {
          count = 1;
          firstIsWait = false;
        };
        waitLoopback = {
          count = 1;
          firstIsWait = false;
        };
      };
    };
  };
in
pkgs.runCommand "proxy-assertions" { execStart = recommendedProxyExecStart; } (
  if wrong == [ ] then
    ''
      set -euo pipefail
      conf=$(printf '%s' "$execStart" | sed -n "s/.* -c '\([^']*\)'.*/\1/p")
      if [ -z "$conf" ] || [ ! -r "$conf" ]; then
        echo "failed to locate rendered nginx.conf from ExecStart: $execStart" >&2
        exit 1
      fi
      host_count=$(grep -c 'proxy_set_header Host \$host;' "$conf")
      if [ "$host_count" -ne 3 ]; then
        echo "expected 3 proxy_set_header Host lines, got $host_count" >&2
        exit 1
      fi
      # nginx/default.nix:292-298 includes recommendedProxyConfig once at http {} scope when enabled globally;
      # none of the three proxied locations should include it a second time.
      loc_includes=$(awk '/location / { in_loc=1 } in_loc && /recommended-proxy_set_header-headers/ { c++ } in_loc && /^        \}/ { in_loc=0 } END { print c+0 }' "$conf")
      if [ "$loc_includes" -ne 0 ]; then
        echo "expected 0 recommended-proxy_set_header-headers includes inside location blocks, got $loc_includes" >&2
        exit 1
      fi
      total_includes=$(grep -c 'recommended-proxy_set_header-headers' "$conf")
      if [ "$total_includes" -ne 1 ]; then
        echo "expected exactly 1 top-level recommended-proxy_set_header-headers include, got $total_includes" >&2
        exit 1
      fi
      # limit_req_status / limit_conn_status must be scoped inside service vhosts, never at http {} scope.
      http_prefix_status=$(awk '/^[[:space:]]*server[[:space:]]*\{/ { exit } /limit_(req|conn)_status/ { c++ } END { print c+0 }' "$conf")
      if [ "$http_prefix_status" -ne 0 ]; then
        echo "expected 0 limit_*_status directives at http {} scope, got $http_prefix_status" >&2
        exit 1
      fi
      req_status_count=$(grep -c 'limit_req_status 429;' "$conf")
      conn_status_count=$(grep -c 'limit_conn_status 429;' "$conf")
      if [ "$req_status_count" -ne 3 ] || [ "$conn_status_count" -ne 1 ]; then
        echo "expected 3 limit_req_status and 1 limit_conn_status in service vhosts, got $req_status_count and $conn_status_count" >&2
        exit 1
      fi
      if ! grep -Fq 'limit_req zone=tender_stack_req_vss_regtest burst=80 nodelay;' "$conf"; then
        echo "expected rendered VSS limit_req with default burst=80 in $conf" >&2
        exit 1
      fi
      touch $out
    ''
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
