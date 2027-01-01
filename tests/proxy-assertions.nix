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
    security.acme.defaults.webroot = "/var/lib/acme/acme-challenge";
    services.nginx.virtualHosts."vss.example.test".serverAliases = [ "vss-alt.example.test" ];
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

  dns01ProxyProtocolOnlyCfg = eval {
    imports = [ vssBackend ];
    security.acme.defaults.webroot = "/var/lib/acme/acme-challenge";
    services.tender-stack.proxy = {
      enable = true;
      bindAddresses = [ "198.51.100.2" ];
      firewall.interfaces = [ "wg-relay" ];
      proxyProtocol = {
        enable = true;
        trustedProxies = [ "198.51.100.1" ];
      };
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

  proxyProtocolMixedCfg = eval {
    imports = [ vssBackend ];
    services.nginx.virtualHosts."unrelated.example.test" = {
      listen = [
        {
          addr = "127.0.0.1";
          port = 8081;
        }
      ];
      locations."/".return = "200";
    };
    services.tender-stack.proxy = {
      enable = true;
      bindAddresses = [
        "127.0.0.1"
        "198.51.100.2"
        "fd00:0000::2"
      ];
      httpRedirect = true;
      acme.enable = false;
      proxyProtocol = {
        enable = true;
        bindAddresses = [
          "198.51.100.2"
          "fd00::2"
        ];
        trustedProxies = [
          "198.51.100.1"
          "fd00:0000::1"
        ];
      };
      firewall.interfaces = [ "wg-relay" ];
    }
    // customCerts "vss";
  };

  proxyProtocolMixedExecStart = proxyProtocolMixedCfg.systemd.services.nginx.serviceConfig.ExecStart;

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
  directRgsExecStart = customDirectRgsCfg.systemd.services.nginx.serviceConfig.ExecStart;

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
        enableACME = dns01Cfg.services.nginx.virtualHosts."vss.example.test".enableACME;
        useACMEHost = dns01Cfg.services.nginx.virtualHosts."vss.example.test".useACMEHost;
        webroot = dns01Cfg.security.acme.certs."vss.example.test".webroot;
        dnsProvider = dns01Cfg.security.acme.certs."vss.example.test".dnsProvider;
        group = dns01Cfg.security.acme.certs."vss.example.test".group;
        extraDomainNames = dns01Cfg.security.acme.certs."vss.example.test".extraDomainNames;
        reloadServices = dns01Cfg.security.acme.certs."vss.example.test".reloadServices;
        httpRedirect = dns01Cfg.services.tender-stack.proxy.httpRedirect;
      };
      expected = {
        proxyFails = [ ];
        enableACME = false;
        useACMEHost = "vss.example.test";
        webroot = null;
        dnsProvider = "cloudflare";
        group = "nginx";
        extraDomainNames = [ "vss-alt.example.test" ];
        reloadServices = [ "nginx.service" ];
        httpRedirect = false;
      };
    };
    testDns01ProxyProtocolOnlyPassesAllAssertions = {
      expr = {
        allFails = lib.filter (a: !a.assertion) dns01ProxyProtocolOnlyCfg.assertions;
        vhostListen = map (l: {
          inherit (l)
            addr
            port
            ssl
            proxyProtocol
            ;
        }) dns01ProxyProtocolOnlyCfg.services.nginx.virtualHosts."vss.example.test".listen;
        defaultListen = map (l: {
          inherit (l)
            addr
            port
            ssl
            proxyProtocol
            ;
        }) dns01ProxyProtocolOnlyCfg.services.nginx.virtualHosts."_tender-stack-default-https".listen;
        useACMEHost = dns01ProxyProtocolOnlyCfg.services.nginx.virtualHosts."vss.example.test".useACMEHost;
        webroot = dns01ProxyProtocolOnlyCfg.security.acme.certs."vss.example.test".webroot;
        group = dns01ProxyProtocolOnlyCfg.security.acme.certs."vss.example.test".group;
      };
      expected = {
        allFails = [ ];
        vhostListen = [
          {
            addr = "198.51.100.2";
            port = 443;
            ssl = true;
            proxyProtocol = true;
          }
        ];
        defaultListen = [
          {
            addr = "198.51.100.2";
            port = 443;
            ssl = true;
            proxyProtocol = true;
          }
        ];
        useACMEHost = "vss.example.test";
        webroot = null;
        group = "nginx";
      };
    };
    testProxyProtocolMixedListenersAndNormalization = {
      expr = {
        allFails = lib.filter (a: !a.assertion) proxyProtocolMixedCfg.assertions;
        httpsListen = map (l: {
          inherit (l)
            addr
            port
            ssl
            proxyProtocol
            ;
        }) proxyProtocolMixedCfg.services.nginx.virtualHosts."vss.example.test".listen;
        httpListen = map (l: {
          inherit (l)
            addr
            port
            ssl
            proxyProtocol
            ;
        }) proxyProtocolMixedCfg.services.nginx.virtualHosts."vss.example.test-http".listen;
        firewallPorts = proxyProtocolMixedCfg.networking.firewall.interfaces.wg-relay.allowedTCPPorts;
        directNonLoopbackHttpPorts =
          (eval {
            imports = [ vssBackend ];
            services.tender-stack.proxy = {
              enable = true;
              bindAddresses = [
                "192.0.2.10"
                "198.51.100.2"
              ];
              httpRedirect = true;
              acme.enable = false;
              proxyProtocol = {
                enable = true;
                bindAddresses = [ "198.51.100.2" ];
                trustedProxies = [ "198.51.100.1" ];
              };
              firewall.interfaces = [ "eth0" ];
            }
            // customCerts "vss";
          }).networking.firewall.interfaces.eth0.allowedTCPPorts;
      };
      expected = {
        allFails = [ ];
        httpsListen = [
          {
            addr = "127.0.0.1";
            port = 443;
            ssl = true;
            proxyProtocol = false;
          }
          {
            addr = "198.51.100.2";
            port = 443;
            ssl = true;
            proxyProtocol = true;
          }
          {
            addr = "[fd00::2]";
            port = 443;
            ssl = true;
            proxyProtocol = true;
          }
        ];
        httpListen = [
          {
            addr = "127.0.0.1";
            port = 80;
            ssl = false;
            proxyProtocol = false;
          }
        ];
        firewallPorts = [ 443 ];
        directNonLoopbackHttpPorts = [
          80
          443
        ];
      };
    };
    testProxyProtocolAssertions = {
      expr = {
        missingTrusted = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "198.51.100.2" ];
            acme.enable = false;
            proxyProtocol.enable = true;
          }
          // customCerts "vss";
        };
        emptyBindAddresses = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "198.51.100.2" ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              bindAddresses = [ ];
              trustedProxies = [ "198.51.100.1" ];
            };
          }
          // customCerts "vss";
        };
        trustedWhileDisabled = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            acme.enable = false;
            proxyProtocol.trustedProxies = [ "198.51.100.1" ];
          }
          // customCerts "vss";
        };
        bindNotInBindAddresses = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "198.51.100.2" ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              bindAddresses = [ "198.51.100.9" ];
              trustedProxies = [ "198.51.100.1" ];
            };
          }
          // customCerts "vss";
        };
        wildcardProxyBind = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [
              "0.0.0.0"
              "::"
            ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              trustedProxies = [ "198.51.100.1" ];
            };
          }
          // customCerts "vss";
        };
        sameFamilyV4WildcardCollapse = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [
              "0.0.0.0"
              "198.51.100.2"
            ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              bindAddresses = [ "198.51.100.2" ];
              trustedProxies = [ "198.51.100.1" ];
            };
          }
          // customCerts "vss";
        };
        sameFamilyV6WildcardCollapse = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [
              "::"
              "fd00::2"
            ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              bindAddresses = [ "fd00::2" ];
              trustedProxies = [ "fd00::1" ];
            };
          }
          // customCerts "vss";
        };
        crossFamilyWildcardAllowed = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [
              "::"
              "198.51.100.2"
            ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              bindAddresses = [ "198.51.100.2" ];
              trustedProxies = [ "198.51.100.1" ];
            };
          }
          // customCerts "vss";
        };
        wildcardTrustedProxy = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "198.51.100.2" ];
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              trustedProxies = [
                "0.0.0.0"
                "::"
              ];
            };
          }
          // customCerts "vss";
        };
        incompatibleWithHttp01 = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [
              "192.0.2.10"
              "198.51.100.2"
            ];
            acme = {
              enable = true;
              email = "ops@example.test";
              acceptTerms = true;
            };
            proxyProtocol = {
              enable = true;
              bindAddresses = [ "198.51.100.2" ];
              trustedProxies = [ "198.51.100.1" ];
            };
            vss.regtest = {
              enable = true;
              domain = "vss.example.test";
            };
          };
        };
        httpRedirectAllProxyProtocol = failing {
          imports = [ vssBackend ];
          services.tender-stack.proxy = {
            enable = true;
            bindAddresses = [ "198.51.100.2" ];
            httpRedirect = true;
            acme.enable = false;
            proxyProtocol = {
              enable = true;
              trustedProxies = [ "198.51.100.1" ];
            };
          }
          // customCerts "vss";
        };
      };
      expected = {
        missingTrusted = [
          "services.tender-stack.proxy.proxyProtocol.enable requires at least one exact address in services.tender-stack.proxy.proxyProtocol.trustedProxies."
        ];
        emptyBindAddresses = [
          "services.tender-stack.proxy.proxyProtocol.enable requires at least one address in services.tender-stack.proxy.proxyProtocol.bindAddresses."
        ];
        trustedWhileDisabled = [
          "services.tender-stack.proxy.proxyProtocol.trustedProxies is set while services.tender-stack.proxy.proxyProtocol.enable is false: enable proxyProtocol or clear trustedProxies."
        ];
        bindNotInBindAddresses = [
          "services.tender-stack.proxy.proxyProtocol.bindAddresses contains address(es) not in services.tender-stack.proxy.bindAddresses: 198.51.100.9."
        ];
        wildcardProxyBind = [
          "services.tender-stack.proxy.proxyProtocol.bindAddresses cannot contain wildcard address(es) (0.0.0.0, ::): name explicit tunnel or interface address(es)."
        ];
        sameFamilyV4WildcardCollapse = [
          "services.tender-stack.proxy.bindAddresses cannot contain IPv4 wildcard 0.0.0.0 while services.tender-stack.proxy.proxyProtocol.bindAddresses names IPv4 address(es) (wildcard collapse would drop proxy_protocol): list explicit LAN and tunnel IPv4 addresses in bindAddresses instead of 0.0.0.0."
        ];
        sameFamilyV6WildcardCollapse = [
          "services.tender-stack.proxy.bindAddresses cannot contain IPv6 wildcard :: while services.tender-stack.proxy.proxyProtocol.bindAddresses names IPv6 address(es) (wildcard collapse would drop proxy_protocol): list explicit LAN and tunnel IPv6 addresses in bindAddresses instead of ::."
        ];
        crossFamilyWildcardAllowed = [ ];
        wildcardTrustedProxy = [
          "services.tender-stack.proxy.proxyProtocol.trustedProxies cannot contain wildcard address(es) (0.0.0.0, ::): name exact proxy address(es)."
        ];
        incompatibleWithHttp01 = [
          "services.tender-stack.proxy.proxyProtocol.enable is incompatible with HTTP-01 ACME: configure services.tender-stack.proxy.acme.dnsProvider for DNS-01 or disable ACME."
        ];
        httpRedirectAllProxyProtocol = [
          "services.tender-stack.proxy.httpRedirect cannot be enabled when every address in services.tender-stack.proxy.bindAddresses uses proxyProtocol: disable httpRedirect or add a direct bindAddress."
        ];
      };
    };
    testProxyProtocolAndCertCheckTypes = {
      expr = [
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "trustedProxies" ] {
          services.tender-stack.proxy.proxyProtocol.trustedProxies = [ "198.51.100.1" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "trustedProxies" ] {
          services.tender-stack.proxy.proxyProtocol.trustedProxies = [ "198.51.100.0/24" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "trustedProxies" ] {
          services.tender-stack.proxy.proxyProtocol.trustedProxies = [ "0.0.0.0/0" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "trustedProxies" ] {
          services.tender-stack.proxy.proxyProtocol.trustedProxies = [ "::ffff:198.51.100.1" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "trustedProxies" ] {
          services.tender-stack.proxy.proxyProtocol.trustedProxies = [ "fe80::1" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "trustedProxies" ] {
          services.tender-stack.proxy.proxyProtocol.trustedProxies = [ "relay.example.test" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "bindAddresses" ] {
          services.tender-stack.proxy.proxyProtocol.bindAddresses = [ "198.51.100.0/24" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "bindAddresses" ] {
          services.tender-stack.proxy.proxyProtocol.bindAddresses = [ "::ffff:198.51.100.2" ];
        })
        (admits [ "services" "tender-stack" "proxy" "proxyProtocol" "bindAddresses" ] {
          services.tender-stack.proxy.proxyProtocol.bindAddresses = [ "fe80::2" ];
        })
        (admits [ "services" "tender-stack" "proxy" "acme" "certCheckMinValidDays" ] {
          services.tender-stack.proxy.acme.certCheckMinValidDays = 14;
        })
        (admits [ "services" "tender-stack" "proxy" "acme" "certCheckMinValidDays" ] {
          services.tender-stack.proxy.acme.certCheckMinValidDays = 0;
        })
        (admits [ "services" "tender-stack" "proxy" "acme" "certCheckGraceSeconds" ] {
          services.tender-stack.proxy.acme.certCheckGraceSeconds = 0;
        })
        (admits [ "services" "tender-stack" "proxy" "acme" "certCheckGraceSeconds" ] {
          services.tender-stack.proxy.acme.certCheckGraceSeconds = -1;
        })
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
        true
        false
        true
        false
      ];
    };
    testCertCheckUnitWiring = {
      expr = {
        dns01HasService = dns01Cfg.systemd.services ? tender-stack-proxy-cert-check;
        dns01HasTimer = dns01Cfg.systemd.timers ? tender-stack-proxy-cert-check;
        http01HasService = http01Cfg.systemd.services ? tender-stack-proxy-cert-check;
        http01HasTimer = http01Cfg.systemd.timers ? tender-stack-proxy-cert-check;
        customHasService = customDirectRgsCfg.systemd.services ? tender-stack-proxy-cert-check;
        customHasTimer = customDirectRgsCfg.systemd.timers ? tender-stack-proxy-cert-check;
        requisite = dns01Cfg.systemd.services.tender-stack-proxy-cert-check.requisite;
        dynamicUser = dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.DynamicUser;
        groups = dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.SupplementaryGroups;
        privateNetwork =
          dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.PrivateNetwork;
        restrictAf =
          dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.RestrictAddressFamilies;
        onCalendar = dns01Cfg.systemd.timers.tender-stack-proxy-cert-check.timerConfig.OnCalendar;
      };
      expected = {
        dns01HasService = true;
        dns01HasTimer = true;
        http01HasService = true;
        http01HasTimer = true;
        customHasService = false;
        customHasTimer = false;
        requisite = [ "nginx.service" ];
        dynamicUser = true;
        groups = [ "nginx" ];
        privateNetwork = true;
        restrictAf = "none";
        onCalendar = "hourly";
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
          recommendedProxyCfg.services.nginx.virtualHosts."rgs.example.test".locations."~ \"^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$\"".recommendedProxySettings;
        rgsDirectTryFiles =
          customDirectRgsCfg.services.nginx.virtualHosts."rgs.example.test".locations."~ \"^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$\"".tryFiles;
      };
      expected = {
        vss = false;
        esplora = false;
        rgs = false;
        rgsDirectTryFiles = "/v2/$variant$ts.bin /v2/\${variant}0.bin =404";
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
        directRgsBound = customDirectRgsCfg.services.tender-stack.rgs.regtest.boundSymlinksToScope;
        directRgsBoundEnv =
          customDirectRgsCfg.systemd.services.rgs-regtest.environment.RAPID_GOSSIP_SYNC_SERVER_BOUND_SYMLINKS_TO_SCOPE;
        httpRgsBound = customHttpRgsCfg.services.tender-stack.rgs.regtest.boundSymlinksToScope;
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
        directRgsBound = true;
        directRgsBoundEnv = "true";
        httpRgsBound = true;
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
pkgs.runCommand "proxy-assertions"
  {
    execStart = recommendedProxyExecStart;
    inherit directRgsExecStart;
    proxyProtocolExecStart = proxyProtocolMixedExecStart;
  }
  (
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
        grep -qF 'location ~ "^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$" {' "$conf"

        direct_conf=$(printf '%s' "$directRgsExecStart" | sed -n "s/.* -c '\([^']*\)'.*/\1/p")
        if [ -z "$direct_conf" ] || [ ! -r "$direct_conf" ]; then
          echo "failed to locate rendered direct RGS nginx.conf from ExecStart: $directRgsExecStart" >&2
          exit 1
        fi
        grep -qF 'location ~ "^/snapshot/v2/(?<variant>pruned/|)(?<ts>[0-9]{1,10})$" {' "$direct_conf"
        grep -qF 'try_files /v2/$variant$ts.bin /v2/''${variant}0.bin =404;' "$direct_conf"

        pp_conf=$(printf '%s' "$proxyProtocolExecStart" | sed -n "s/.* -c '\([^']*\)'.*/\1/p")
        if [ -z "$pp_conf" ] || [ ! -r "$pp_conf" ]; then
          echo "failed to locate rendered proxyProtocol nginx.conf from ExecStart: $proxyProtocolExecStart" >&2
          exit 1
        fi
        # set_real_ip_from / real_ip_header must stay scoped inside HTTPS proxy server {} blocks, never http {}, port-80, or unrelated vhosts.
        pp_http_scope=$(awk '/^[[:space:]]*server[[:space:]]*\{/ { exit } /(set_real_ip_from|real_ip_header)/ { c++ } END { print c+0 }' "$pp_conf")
        if [ "$pp_http_scope" -ne 0 ]; then
          echo "expected 0 realip directives at http {} scope, got $pp_http_scope" >&2
          exit 1
        fi
        v4_realip=$(grep -c 'set_real_ip_from 198\.51\.100\.1/32;' "$pp_conf")
        v6_realip=$(grep -c 'set_real_ip_from fd00::1/128;' "$pp_conf")
        hdr_realip=$(grep -c 'real_ip_header proxy_protocol;' "$pp_conf")
        if [ "$v4_realip" -ne 2 ] || [ "$v6_realip" -ne 2 ] || [ "$hdr_realip" -ne 2 ]; then
          echo "expected 2 each of v4/v6 set_real_ip_from and real_ip_header in HTTPS blocks, got $v4_realip/$v6_realip/$hdr_realip" >&2
          exit 1
        fi
        unrelated_realip=$(awk '
          /^[[:space:]]*server[[:space:]]*\{/ { block=""; in_srv=1 }
          in_srv { block = block $0 "\n" }
          in_srv && /^[[:space:]]*\}[[:space:]]*$/ && $0 ~ /^    \}/ {
            in_srv=0
            if (block ~ /server_name unrelated\.example\.test ;/ && block ~ /(set_real_ip_from|real_ip_header)/) c++
          }
          END { print c+0 }
        ' "$pp_conf")
        if [ "$unrelated_realip" -ne 0 ]; then
          echo "unrelated.example.test leaked realip directives" >&2
          exit 1
        fi
        grep -qE 'listen 198\.51\.100\.2:443 ssl .*proxy_protocol[ ;]' "$pp_conf"
        grep -qE 'listen \[fd00::2\]:443 ssl .*proxy_protocol[ ;]' "$pp_conf"
        if grep -qE 'listen 127\.0\.0\.1:443 .*proxy_protocol' "$pp_conf"; then
          echo "direct listener 127.0.0.1:443 unexpectedly enabled proxy_protocol" >&2
          exit 1
        fi
        if grep -qE 'listen (198\.51\.100\.2|\[fd00::2\]):80' "$pp_conf"; then
          echo "proxyProtocol listener unexpectedly opened port 80" >&2
          exit 1
        fi
        grep -qF 'port 80 reachability for /.well-known/acme-challenge/' ${http01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.ExecStart}
        if grep -qF 'acme.environmentFile' ${http01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.ExecStart}; then
          echo "HTTP-01 cert-check unexpectedly referenced acme.environmentFile" >&2
          exit 1
        fi
        grep -qF 'services.tender-stack.proxy.acme.environmentFile' ${dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.ExecStart}
        grep -qF 'then run systemctl start acme-order-renew-$domain.service' ${dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.ExecStart}
        grep -qF 'failed to parse certificate ($cert); inspect journalctl -u acme-order-renew-$domain.service and run systemctl start acme-order-renew-$domain.service' ${dns01Cfg.systemd.services.tender-stack-proxy-cert-check.serviceConfig.ExecStart}
        touch $out
      ''
    else
      "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
  )
