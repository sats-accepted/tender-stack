{
  self,
  nixpkgs,
  pkgs,
}:
let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;

  servicePackages = [
    "bitcoind"
    "bitcoind-mutinynet"
    "blockstream-electrs"
    "fulcrum"
    "ldk-server"
    "ldk-server-upstream"
    "rapid-gossip-sync-server"
    "vss-server"
  ];

  combined = pkgs.nixos [
    self.nixosModules.default
    self.nixosModules.bitcoind
    self.nixosModules.deployment
    self.nixosModules.esplora
    self.nixosModules.fulcrum
    self.nixosModules.ldk-server
    self.nixosModules.metrics
    self.nixosModules.profiles
    self.nixosModules.proxy
    self.nixosModules.relay
    self.nixosModules.relay-client
    self.nixosModules.rgs
    self.nixosModules.regtest
    self.nixosModules.security
    self.nixosModules.status
    self.nixosModules.vss-server
    { system.stateVersion = lib.trivial.release; }
  ];

  markerFulcrum = pkgs.runCommand "marker-fulcrum" { } "mkdir -p $out/bin";

  customPkgs =
    bitcoindVersion:
    pkgs.extend (
      _final: prev: {
        fulcrum = markerFulcrum;
        bitcoind = prev.bitcoind.overrideAttrs {
          version = bitcoindVersion;
          __intentionallyOverridingVersion = true;
        };
      }
    );

  evalWith =
    bitcoindVersion: locked:
    ((customPkgs bitcoindVersion).nixos [
      self.nixosModules.default
      {
        services.tender-stack.useVersionLockedPkgs = locked;
        system.stateVersion = lib.trivial.release;
      }
    ]).config;

  overlaid = pkgs.extend self.overlays.default;
  overlaidWithSwap = pkgs.extend (
    lib.composeManyExtensions [
      self.overlays.default
      (final: _prev: { bitcoind = final.tender-stack.bitcoind-mutinynet; })
    ]
  );

  resolverMasked =
    (pkgs.nixos [
      self.nixosModules.default
      {
        services = {
          tender-stack = {
            vss-server.mutinynet = {
              enable = true;
              backup = {
                enable = true;
                directory = "/mnt/backup/vss-mutinynet";
              };
            };
            rgs.mutinynet = {
              enable = true;
              backup = {
                enable = true;
                directory = "/mnt/backup/rgs-mutinynet";
              };
            };
            esplora.mutinynet.enable = true;
            fulcrum.mutinynet.enable = true;
            regtest.enable = true;
          };
          nscd.enableNsncd = false;
          resolved.enable = true;
        };
        system.stateVersion = lib.trivial.release;
      }
    ]).config;

  lsps2Terms = {
    enable = true;
    openingFeePpm = 10000;
    minOpeningFeeMsat = 0;
    minPaymentSizeMsat = 1010102;
    maxPaymentSizeMsat = 250000000;
    overProvisioningPpm = 1000000;
  };

  allNetworks = pkgs.nixos [
    self.nixosModules.default
    {
      services.tender-stack = {
        bitcoind = {
          mainnet = {
            enable = true;
            p2p.listen = true;
          };
          regtest = {
            enable = true;
            p2p.listen = true;
          };
          mutinynet = {
            enable = true;
            p2p.listen = true;
          };
          testnet4 = {
            enable = true;
            p2p.listen = true;
          };
          signet = {
            enable = true;
            p2p.listen = true;
          };
        };
        esplora = {
          mainnet.enable = true;
          regtest.enable = true;
          mutinynet.enable = true;
          testnet4.enable = true;
          signet.enable = true;
        };
        fulcrum = {
          mainnet.enable = true;
          regtest.enable = true;
          mutinynet.enable = true;
          testnet4.enable = true;
          signet.enable = true;
        };
        rgs = {
          mainnet.enable = true;
          regtest.enable = true;
          mutinynet.enable = true;
          signet = {
            enable = true;
            peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
          };
        };
        ldk-server = {
          regtest.enable = true;
          mutinynet = {
            enable = true;
            lsps2 = lsps2Terms;
          };
          testnet4 = {
            enable = true;
            lsps2 = lsps2Terms;
          };
          signet = {
            enable = true;
            lsps2 = lsps2Terms;
          };
        };
        vss-server = {
          mainnet = {
            enable = true;
            acknowledgeNoBackup = true;
          };
          regtest.enable = true;
          mutinynet.enable = true;
          testnet4.enable = true;
          signet.enable = true;
        };
        regtest.enable = true;
        status.enable = true;
        metrics = {
          enable = true;
          vmagent = {
            enable = true;
            remoteWrite.url = "https://metrics.example.test/api/v1/write";
          };
        };
      };
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "/dev/null";
        fsType = "ext4";
      };
      system.stateVersion = lib.trivial.release;
    }
  ];

  allSvcs = allNetworks.config.systemd.services;
  nixPrefix = "${toString ../nix}/";
  allOwnedUnits = lib.unique (
    lib.concatMap (def: builtins.attrNames def.value) (
      builtins.filter (
        def: lib.hasPrefix nixPrefix def.file
      ) allNetworks.options.systemd.services.definitionsWithLocations
    )
  );
  allStateDirs =
    map (d: "/var/lib/${d}") (
      lib.concatMap (u: lib.toList (allSvcs.${u}.serviceConfig.StateDirectory or [ ])) allOwnedUnits
    )
    ++ lib.mapAttrsToList (_: b: b.dataDir) allNetworks.config.services.bitcoind;
  primaryStaticUnits =
    map (n: "bitcoind-${n}") [
      "mainnet"
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++ map (n: "rgs-${n}") [
      "mainnet"
      "regtest"
      "mutinynet"
      "signet"
    ]
    ++ map (n: "rgs-${n}-postgresql") [
      "mainnet"
      "regtest"
      "mutinynet"
      "signet"
    ]
    ++ map (n: "ldk-server-${n}") [
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++ map (n: "vss-server-${n}") [
      "mainnet"
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++ map (n: "vss-${n}-postgresql") [
      "mainnet"
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ];
  actualStaticUsers = map (u: allSvcs.${u}.serviceConfig.User) primaryStaticUnits;

  expectedUnits =
    map (n: "bitcoind-${n}") [
      "mainnet"
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++ map (n: "esplora-${n}") [
      "mainnet"
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++ map (n: "fulcrum-${n}") [
      "mainnet"
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++
      lib.concatMap
        (n: [
          "rgs-${n}"
          "rgs-${n}-postgresql"
          "rgs-${n}-http"
          "rgs-${n}-freshness-check"
        ])
        [
          "mainnet"
          "regtest"
          "mutinynet"
          "signet"
        ]
    ++ map (n: "ldk-server-${n}") [
      "regtest"
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++ map (n: "ldk-server-${n}-rpc-password") [
      "mutinynet"
      "testnet4"
      "signet"
    ]
    ++
      lib.concatMap
        (n: [
          "vss-server-${n}"
          "vss-${n}-postgresql"
        ])
        [
          "mainnet"
          "regtest"
          "mutinynet"
          "testnet4"
          "signet"
        ]
    ++ [
      "regtest-payer"
      "regtest-lsp-grpc"
      "regtest-payer-grpc"
      "regtest-export"
      "tender-stack-node-exporter"
      "tender-stack-metrics-collect"
      "tender-stack-vmagent"
    ];

  enabledFlags =
    cfg:
    let
      stack = cfg.services.tender-stack;
      perNetwork = service: lib.mapAttrsToList (_: net: net.enable) stack.${service};
    in
    [
      stack.regtest.enable
      stack.relay.enable
      stack.relay-client.enable
      stack.security.dbusHideProcessInformation
      stack.status.enable
      stack.metrics.enable
      stack.metrics.vmagent.enable
      stack.profiles.hardenedHost.enable
      stack.profiles.privateNode.enable
      stack.profiles.routingNode.enable
      stack.profiles.walletBackend.enable
      stack.profiles.fullLsp.enable
    ]
    ++ perNetwork "bitcoind"
    ++ perNetwork "esplora"
    ++ perNetwork "fulcrum"
    ++ perNetwork "ldk-server"
    ++ perNetwork "rgs"
    ++ perNetwork "vss-server";

  # templates/default as a deployment repository would evaluate it, with this tree as its tender-stack input.
  template = lib.fix (
    this:
    (import ../templates/default/flake.nix).outputs {
      self = this;
      tender-stack = self;
      inherit nixpkgs;
    }
  );
  templateSystem =
    modules:
    (nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [ template.nixosModules.node ] ++ modules;
    }).config;
  templateHost = templateSystem [
    {
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "/dev/null";
        fsType = "ext4";
      };
    }
  ];
  templateHostFor =
    hostPlatform:
    (nixpkgs.lib.nixosSystem {
      modules = [
        template.nixosModules.node
        {
          nixpkgs.hostPlatform = hostPlatform;
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
        }
      ];
    }).config;
  templateHostX86 = templateHostFor "x86_64-linux";
  templateHostArm = templateHostFor "aarch64-linux";
  templateVm = (templateSystem [ ]).virtualisation.vmVariant;
  templateWithProxy = lib.fix (
    this:
    let
      base = (import ../templates/default/flake.nix).outputs {
        self = this;
        tender-stack = self;
        inherit nixpkgs;
      };
    in
    base
    // {
      nixosModules = base.nixosModules // {
        node = {
          imports = [
            base.nixosModules.node
            {
              services.tender-stack.proxy = {
                enable = true;
                acme.enable = false;
                esplora.mutinynet = {
                  enable = true;
                  domain = "esplora.example.test";
                  sslCertificate = "/etc/ssl/certs/esplora.crt";
                  sslCertificateKey = "/run/secrets/esplora.key";
                };
              };
            }
          ];
        };
      };
    }
  );
  vmStub = pkgs.writeShellScript "vm-stub" ''
    printf 'QEMU_NET_OPTS=%s\n' "''${QEMU_NET_OPTS:-}"
    printf 'ARGS=%s\n' "$*"
  '';
  templateVmStub = template.packages.${system}.vm.passthru.mkWrapper "${vmStub}";
  templateProxyVmStub = templateWithProxy.packages.${system}.vm.passthru.mkWrapper "${vmStub}";

  wrong = lib.runTests {
    testTemplateVmEvaluates = {
      expr = {
        package = builtins.isString template.packages.${system}.vm.drvPath;
        aarch64 = builtins.isString template.packages.aarch64-linux.vm.drvPath;
        failed = lib.filter (a: !a.assertion) templateVm.assertions;
        autologin = templateVm.services.getty.autologinUser;
        ssh = templateVm.services.openssh.enable;
      };
      expected = {
        package = true;
        aarch64 = true;
        failed = [ ];
        autologin = "root";
        ssh = false;
      };
    };
    testTemplateHostHasNoAutologin = {
      expr = {
        failed = lib.filter (a: !a.assertion) templateHost.assertions;
        autologin = templateHost.services.getty.autologinUser;
        esploraBind = templateHost.services.tender-stack.esplora.mutinynet.bindAddress;
        esploraIfaces = templateHost.services.tender-stack.esplora.mutinynet.firewall.interfaces;
      };
      expected = {
        failed = [ ];
        autologin = null;
        esploraBind = "127.0.0.1";
        esploraIfaces = [ ];
      };
    };
    testTemplateVmBindsClientServicesOnEth0 = {
      expr = {
        esploraBind = templateVm.services.tender-stack.esplora.mutinynet.bindAddress;
        esploraIfaces = templateVm.services.tender-stack.esplora.mutinynet.firewall.interfaces;
        vssBind = templateVm.services.tender-stack.vss-server.mutinynet.bindAddress;
        rgsBind = templateVm.services.tender-stack.rgs.mutinynet.bindAddress;
        ldkBind = templateVm.services.tender-stack.ldk-server.mutinynet.bindAddress;
        hostOverridesSafe =
          let
            cfg =
              (templateSystem [
                {
                  networking.firewall.enable = false;
                  services.tender-stack = {
                    fulcrum.mutinynet = {
                      enable = true;
                      bindAddress = "127.0.0.1";
                      firewall.managed = false;
                    };
                    esplora.mutinynet = {
                      bindAddress = "127.0.0.1";
                      firewall.managed = false;
                    };
                    vss-server.mutinynet.firewall.managed = false;
                    rgs.mutinynet.firewall.managed = false;
                    ldk-server.mutinynet.firewall.managed = false;
                  };
                }
              ]).virtualisation.vmVariant;
          in
          {
            failed = lib.filter (a: !a.assertion) cfg.assertions;
            fulcrumBind = cfg.services.tender-stack.fulcrum.mutinynet.bindAddress;
            fulcrumIfaces = cfg.services.tender-stack.fulcrum.mutinynet.firewall.interfaces;
            esploraBind = cfg.services.tender-stack.esplora.mutinynet.bindAddress;
          };
      };
      expected = {
        esploraBind = "0.0.0.0";
        esploraIfaces = [ "eth0" ];
        vssBind = "0.0.0.0";
        rgsBind = "0.0.0.0";
        ldkBind = "0.0.0.0";
        hostOverridesSafe = {
          failed = [ ];
          fulcrumBind = "0.0.0.0";
          fulcrumIfaces = [ "eth0" ];
          esploraBind = "0.0.0.0";
        };
      };
    };
    testTemplateHostPlatforms = {
      expr = {
        x86 = {
          system = templateHostX86.nixpkgs.hostPlatform.system;
          failed = lib.filter (a: !a.assertion) templateHostX86.assertions;
          autologin = templateHostX86.services.getty.autologinUser;
        };
        arm = {
          system = templateHostArm.nixpkgs.hostPlatform.system;
          failed = lib.filter (a: !a.assertion) templateHostArm.assertions;
          autologin = templateHostArm.services.getty.autologinUser;
        };
      };
      expected = {
        x86 = {
          system = "x86_64-linux";
          failed = [ ];
          autologin = null;
        };
        arm = {
          system = "aarch64-linux";
          failed = [ ];
          autologin = null;
        };
      };
    };
    testTemplateVmLoopbackForwards = {
      expr = {
        default = template.packages.${system}.vm.passthru.loopbackForwards;
        withProxy = templateWithProxy.packages.${system}.vm.passthru.loopbackForwards;
        proxyVmFailed =
          let
            cfg =
              (nixpkgs.lib.nixosSystem {
                inherit system;
                modules = [ templateWithProxy.nixosModules.node ];
              }).config.virtualisation.vmVariant;
          in
          {
            failed = lib.filter (a: !a.assertion) cfg.assertions;
            proxiedEsploraBind = cfg.services.tender-stack.esplora.mutinynet.bindAddress;
            proxyBinds = cfg.services.tender-stack.proxy.bindAddresses;
          };
        proxyProtocolAcmeVm =
          let
            evalVariant =
              extraProxy:
              (nixpkgs.lib.nixosSystem {
                inherit system;
                modules = [
                  template.nixosModules.node
                  {
                    services.tender-stack.proxy = {
                      enable = true;
                      bindAddresses = [ "198.51.100.2" ];
                      firewall.interfaces = [ "eth0" ];
                      acme = {
                        enable = true;
                        email = "ops@example.test";
                        acceptTerms = true;
                        dnsProvider = "cloudflare";
                      };
                      esplora.mutinynet = {
                        enable = true;
                        domain = "esplora.example.test";
                      };
                    }
                    // extraProxy;
                  }
                ];
              }).config.virtualisation.vmVariant;
            defaultPp = evalVariant {
              proxyProtocol = {
                enable = true;
                trustedProxies = [ "198.51.100.1" ];
              };
            };
            explicitPp = evalVariant {
              proxyProtocol = {
                enable = true;
                bindAddresses = [ "198.51.100.2" ];
                trustedProxies = [ "198.51.100.1" ];
              };
            };
          in
          {
            defaultFailed = lib.filter (a: !a.assertion) defaultPp.assertions;
            explicitFailed = lib.filter (a: !a.assertion) explicitPp.assertions;
            proxyProtocolEnable = explicitPp.services.tender-stack.proxy.proxyProtocol.enable;
            trustedProxies = explicitPp.services.tender-stack.proxy.proxyProtocol.trustedProxies;
            certCheckGraceSeconds = explicitPp.services.tender-stack.proxy.acme.certCheckGraceSeconds;
          };
        relayClientVm =
          let
            cfg =
              (nixpkgs.lib.nixosSystem {
                inherit system;
                modules = [
                  template.nixosModules.node
                  {
                    services.tender-stack.relay-client = {
                      enable = true;
                      endpoint = "198.51.100.1:51820";
                      serverPublicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
                      allowedTCPPorts = [ 443 ];
                    };
                  }
                ];
              }).config.virtualisation.vmVariant;
          in
          {
            failed = lib.filter (a: !a.assertion) cfg.assertions;
            relayClientEnable = cfg.services.tender-stack.relay-client.enable;
          };
      };
      expected = {
        default = [
          {
            label = "esplora-mutinynet";
            hostPort = 3003;
            guestPort = 3003;
          }
          {
            label = "vss-server-mutinynet";
            hostPort = 38080;
            guestPort = 38080;
          }
          {
            label = "rgs-mutinynet-http";
            hostPort = 38011;
            guestPort = 38011;
          }
          {
            label = "ldk-server-mutinynet-p2p";
            hostPort = 39735;
            guestPort = 39735;
          }
        ];
        withProxy = [
          {
            label = "vss-server-mutinynet";
            hostPort = 38080;
            guestPort = 38080;
          }
          {
            label = "rgs-mutinynet-http";
            hostPort = 38011;
            guestPort = 38011;
          }
          {
            label = "ldk-server-mutinynet-p2p";
            hostPort = 39735;
            guestPort = 39735;
          }
          {
            label = "proxy-https";
            hostPort = 8443;
            guestPort = 443;
          }
        ];
        proxyVmFailed = {
          failed = [ ];
          proxiedEsploraBind = "127.0.0.1";
          proxyBinds = [ "0.0.0.0" ];
        };
        proxyProtocolAcmeVm = {
          defaultFailed = [ ];
          explicitFailed = [ ];
          proxyProtocolEnable = false;
          trustedProxies = [ ];
          certCheckGraceSeconds = 365 * 86400;
        };
        relayClientVm = {
          failed = [ ];
          relayClientEnable = false;
        };
      };
    };
    testTenderStackIsTheOneToolPackage = {
      expr = {
        default = self.packages.${system}.default.drvPath == self.packages.${system}.tender-stack.drvPath;
        aarch64 = builtins.isString self.packages.aarch64-linux.tender-stack.drvPath;
        standalone = lib.filter (name: self.packages.${system} ? ${name}) [
          "tender-stack-bootstrap"
          "tender-stack-init"
        ];
      };
      expected = {
        default = true;
        aarch64 = true;
        standalone = [ ];
      };
    };
    testRelayInterfaceCollision = {
      expr =
        let
          cfg =
            (pkgs.nixos [
              self.nixosModules.default
              {
                boot.loader.grub.enable = false;
                fileSystems."/" = {
                  device = "/dev/null";
                  fsType = "ext4";
                };
                system.stateVersion = lib.trivial.release;
                services.tender-stack = {
                  relay.enable = true;
                  relay-client = {
                    enable = true;
                    endpoint = "198.51.100.1:51820";
                    serverPublicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
                  };
                };
              }
            ]).config;
        in
        map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
      expected = [
        "services.tender-stack.relay.tunnel.interface (wg-relay) collides with services.tender-stack.relay-client.interface: assign distinct WireGuard interface names."
      ];
    };
    testRelayAndProxyCollision = {
      expr =
        let
          cfg =
            (pkgs.nixos [
              self.nixosModules.default
              {
                boot.loader.grub.enable = false;
                fileSystems."/" = {
                  device = "/dev/null";
                  fsType = "ext4";
                };
                system.stateVersion = lib.trivial.release;
                services.tender-stack = {
                  relay.enable = true;
                  esplora.regtest.enable = true;
                  proxy = {
                    enable = true;
                    acme.enable = false;
                    esplora.regtest = {
                      enable = true;
                      domain = "esplora.example.test";
                      sslCertificate = "/etc/ssl/certs/esplora.crt";
                      sslCertificateKey = "/run/secrets/esplora.key";
                    };
                  };
                };
              }
            ]).config;
        in
        map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
      expected = [
        "services.tender-stack.relay cannot be enabled on the same host as services.tender-stack.proxy (both bind port 443): run relay on the VPS and proxy on the origin."
      ];
    };
    testCombinedOptionsExist = {
      expr = lib.all (name: combined.options.services.tender-stack ? ${name}) [
        "bitcoind"
        "deployment"
        "esplora"
        "fulcrum"
        "ldk-server"
        "metrics"
        "profiles"
        "proxy"
        "relay"
        "relay-client"
        "rgs"
        "regtest"
        "reservedPorts"
        "security"
        "vss-server"
        "useVersionLockedPkgs"
      ];
      expected = true;
    };
    testDefaultEnablesNothing = {
      expr = lib.any lib.id (enabledFlags combined.config);
      expected = false;
    };
    testLockedDefault = {
      expr =
        let
          cfg = evalWith "99.0" true;
        in
        {
          fulcrum = cfg.services.tender-stack.fulcrum.mainnet.package.drvPath;
          mutinynet = cfg.services.tender-stack.bitcoind.mutinynet.package.drvPath;
        };
      expected = {
        fulcrum = self.packages.${system}.fulcrum.drvPath;
        mutinynet = self.packages.${system}.bitcoind-mutinynet.drvPath;
      };
    };
    testUnlockedFulcrumLazy = {
      expr = (evalWith "99.0" false).services.tender-stack.fulcrum.mainnet.package.drvPath;
      expected = markerFulcrum.drvPath;
    };
    testUnlockedMutinynetFailsAt99 = {
      expr =
        (builtins.tryEval (evalWith "99.0" false).services.tender-stack.bitcoind.mutinynet.package.drvPath)
        .success;
      expected = false;
    };
    testUnlockedMutinynetControlAt32_1 = {
      expr =
        (builtins.tryEval (evalWith "32.1" false).services.tender-stack.bitcoind.mutinynet.package.drvPath)
        .success;
      expected = true;
    };
    testUnlockedEsploraStaysPinned = {
      expr = (evalWith "99.0" false).services.tender-stack.esplora.mainnet.package.drvPath;
      expected = self.packages.${system}.blockstream-electrs.drvPath;
    };
    testOverlayExportsAll = {
      expr = lib.all (
        name:
        overlaid.tender-stack ? ${name}
        && lib.isDerivation overlaid.tender-stack.${name}
        && builtins.isString overlaid.tender-stack.${name}.drvPath
      ) servicePackages;
      expected = true;
    };
    testOverlayDoesNotShadow = {
      expr = {
        bitcoind = overlaid.bitcoind.drvPath;
        fulcrum = overlaid.fulcrum.drvPath;
      };
      expected = {
        bitcoind = pkgs.bitcoind.drvPath;
        fulcrum = pkgs.fulcrum.drvPath;
      };
    };
    testOverlaySwapNoRecursion = {
      expr =
        builtins.isString overlaidWithSwap.bitcoind.drvPath
        && overlaidWithSwap.bitcoind.drvPath == overlaidWithSwap.tender-stack.bitcoind-mutinynet.drvPath;
      expected = true;
    };
    testAarch64LinuxEval = {
      expr = lib.all (
        name: builtins.isString self.packages.aarch64-linux.${name}.drvPath
      ) servicePackages;
      expected = true;
    };
    testDefaultLeavesHostResolverUntouched = {
      expr = {
        mask = combined.config.services.tender-stack.internal.maskLocalResolvers;
        tmpfiles = lib.any (
          r: lib.hasInfix "/run/nscd" r || lib.hasInfix "/run/systemd/resolve" r || lib.hasInfix "/run/dbus" r
        ) combined.config.systemd.tmpfiles.rules;
        hasPreserve = combined.config.systemd.services.nscd.serviceConfig ? RuntimeDirectoryPreserve;
        hasPre = combined.config.systemd.services.nscd.serviceConfig ? ExecStartPre;
      };
      expected = {
        mask = false;
        tmpfiles = false;
        hasPreserve = false;
        hasPre = false;
      };
    };
    testResolverMaskingScoped = {
      expr =
        let
          svcs = resolverMasked.systemd.services;
          maskedUnits = [
            "vss-server-mutinynet"
            "vss-mutinynet-postgresql"
            "vss-mutinynet-postgresql-backup"
            "vss-mutinynet-postgresql-backup-check"
            "vss-server-regtest"
            "vss-regtest-postgresql"
            "rgs-mutinynet-postgresql"
            "rgs-mutinynet-postgresql-backup"
            "rgs-mutinynet-postgresql-backup-check"
            "rgs-mutinynet-http"
          ];
          unmaskedUnits = [
            "bitcoind-mutinynet"
            "esplora-mutinynet"
            "fulcrum-mutinynet"
            "rgs-mutinynet"
            "rgs-mutinynet-freshness-check"
            "ldk-server-regtest"
            "regtest-payer"
            "regtest-lsp-grpc"
            "regtest-payer-grpc"
            "regtest-export"
          ];
          expectedPaths = [
            "/run/nscd"
            "/run/systemd/resolve"
            "/run/dbus"
          ];
          nscdPre = svcs.nscd.serviceConfig.ExecStartPre;
        in
        {
          mask = resolverMasked.services.tender-stack.internal.maskLocalResolvers;
          rules = lib.all (r: lib.elem r resolverMasked.systemd.tmpfiles.rules) [
            "d /run/nscd :0755 :nscd :nscd -"
            "d /run/systemd/resolve :0755 :systemd-resolve :systemd-resolve -"
            "d /run/dbus :0755 :root :root -"
          ];
          preserve = svcs.nscd.serviceConfig.RuntimeDirectoryPreserve;
          nscdPre = lib.any (
            cmd: lib.hasInfix "HOME=/var/empty" cmd && lib.hasInfix "rm -f /run/nscd/nscd.pid" cmd
          ) nscdPre;
          masked = lib.all (u: svcs.${u}.serviceConfig.InaccessiblePaths == expectedPaths) maskedUnits;
          unmasked = lib.all (u: !(svcs.${u}.serviceConfig ? InaccessiblePaths)) unmaskedUnits;
          grpcFamilies = map (u: svcs.${u}.serviceConfig.RestrictAddressFamilies) [
            "regtest-lsp-grpc"
            "regtest-payer-grpc"
          ];
        };
      expected = {
        mask = true;
        rules = true;
        preserve = true;
        nscdPre = true;
        masked = true;
        unmasked = true;
        grpcFamilies = [
          [
            "AF_INET"
            "AF_INET6"
          ]
          [
            "AF_INET"
            "AF_INET6"
          ]
        ];
      };
    };
    testAllNetworksNoFailingAssertions = {
      expr = lib.filter (a: !a.assertion) allNetworks.config.assertions;
      expected = [ ];
    };
    testBackupStateDirectoryOverlaps = {
      expr =
        let
          overlapMsgs =
            settings:
            let
              cfg =
                (pkgs.nixos [
                  self.nixosModules.default
                  { system.stateVersion = lib.trivial.release; }
                  settings
                ]).config;
            in
            map (a: a.message) (
              lib.filter (a: !a.assertion && lib.hasInfix " overlaps " a.message) cfg.assertions
            );
          vssIn =
            directory: extra:
            overlapMsgs (
              lib.recursiveUpdate {
                services.tender-stack.vss-server.regtest = {
                  enable = true;
                  backup = {
                    enable = true;
                    inherit directory;
                  };
                };
              } extra
            );
          rgsIn =
            directory: extra:
            overlapMsgs (
              lib.recursiveUpdate {
                services.tender-stack.rgs.regtest = {
                  enable = true;
                  peers = [ "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735" ];
                  backup = {
                    enable = true;
                    inherit directory;
                  };
                };
              } extra
            );
          vmagentOn.services.tender-stack = {
            status.enable = true;
            metrics = {
              enable = true;
              vmagent = {
                enable = true;
                remoteWrite.url = "https://metrics.example.test/api/v1/write";
              };
            };
          };
        in
        {
          ldk = vssIn "/var/lib/ldk-server-regtest" {
            services.tender-stack.ldk-server.regtest.enable = true;
          };
          ldkChild = vssIn "/var/lib/ldk-server-regtest/sub" {
            services.tender-stack.ldk-server.regtest.enable = true;
          };
          ldkAutoPw = vssIn "/var/lib/ldk-server-regtest-rpc-password" {
            services.tender-stack.ldk-server.regtest.enable = true;
          };
          ldkAutoPwPrivate = vssIn "/var/lib/private/ldk-server-regtest-rpc-password" {
            services.tender-stack.ldk-server.regtest.enable = true;
          };
          ldkManualPwAllowed = vssIn "/var/lib/ldk-server-regtest-rpc-password" {
            services.tender-stack.ldk-server.regtest = {
              enable = true;
              rpc.passwordFile = "/run/secrets/ldk-rpc";
            };
          };
          ldkManualPwPrivateAllowed = vssIn "/var/lib/private/ldk-server-regtest-rpc-password" {
            services.tender-stack.ldk-server.regtest = {
              enable = true;
              rpc.passwordFile = "/run/secrets/ldk-rpc";
            };
          };
          esplora = vssIn "/var/lib/esplora-regtest" { services.tender-stack.esplora.regtest.enable = true; };
          esploraPrivate = vssIn "/var/lib/private/esplora-regtest" {
            services.tender-stack.esplora.regtest.enable = true;
          };
          fulcrum = vssIn "/var/lib/fulcrum-regtest" { services.tender-stack.fulcrum.regtest.enable = true; };
          fulcrumPrivate = vssIn "/var/lib/private/fulcrum-regtest" {
            services.tender-stack.fulcrum.regtest.enable = true;
          };
          regtestPayer = vssIn "/var/lib/regtest-payer" { services.tender-stack.regtest.enable = true; };
          regtestPayerPrivate = vssIn "/var/lib/private/regtest-payer" {
            services.tender-stack.regtest.enable = true;
          };
          bitcoindData = vssIn "/var/lib/bitcoind-regtest" {
            services.tender-stack.bitcoind.regtest.enable = true;
          };
          bitcoindBlocks = vssIn "/mnt/blocks" {
            services.tender-stack.bitcoind.regtest = {
              enable = true;
              blocksDir = "/mnt/blocks";
            };
          };
          bitcoindBlocksTrailingSlash = vssIn "/mnt/blocks/vss" {
            services.tender-stack.bitcoind.regtest = {
              enable = true;
              blocksDir = "/mnt/blocks/";
            };
          };
          bitcoindBlocksNormalized = vssIn "/mnt/blocks/vss" {
            services.tender-stack.bitcoind.regtest = {
              enable = true;
              blocksDir = "/mnt//tmp/../blocks/.";
            };
          };
          bitcoindBlocksRoot = vssIn "/mnt/backup/vss" {
            services.tender-stack.bitcoind.regtest = {
              enable = true;
              blocksDir = "/";
            };
          };
          rgsBlocks = rgsIn "/mnt/blocks" {
            services.tender-stack.bitcoind.regtest = {
              enable = true;
              blocksDir = "/mnt/blocks";
            };
          };
          rgsLdk = rgsIn "/var/lib/ldk-server-regtest" {
            services.tender-stack.ldk-server.regtest.enable = true;
          };
          vmagent = vssIn "/var/lib/tender-stack-vmagent" vmagentOn;
          vmagentPrivate = vssIn "/var/lib/private/tender-stack-vmagent" vmagentOn;
          relayAutoKey = vssIn "/var/lib/tender-stack-relay" {
            services.tender-stack.relay.enable = true;
          };
          relayAutoKeyPrivate = vssIn "/var/lib/private/tender-stack-relay" {
            services.tender-stack.relay.enable = true;
          };
          relayManualKeyAllowed = vssIn "/var/lib/tender-stack-relay" {
            services.tender-stack.relay = {
              enable = true;
              tunnel.privateKeyFile = "/run/secrets/relay.key";
            };
          };
          relayClientAutoKey = vssIn "/var/lib/tender-stack-relay-client" {
            services.tender-stack.relay-client = {
              enable = true;
              endpoint = "198.51.100.1:51820";
              serverPublicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
            };
          };
          relayClientAutoKeyPrivate = vssIn "/var/lib/private/tender-stack-relay-client" {
            services.tender-stack.relay-client = {
              enable = true;
              endpoint = "198.51.100.1:51820";
              serverPublicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
            };
          };
          relayClientManualKeyAllowed = vssIn "/var/lib/tender-stack-relay-client" {
            services.tender-stack.relay-client = {
              enable = true;
              endpoint = "198.51.100.1:51820";
              serverPublicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
              privateKeyFile = "/run/secrets/relay-client.key";
            };
          };
          s3SkipsOverlap = overlapMsgs {
            services.tender-stack = {
              regtest.enable = true;
              fulcrum.regtest.enable = true;
              bitcoind.regtest.blocksDir = "/mnt/blocks";
              vss-server.regtest.backup = {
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
                };
              };
            };
          };
        };
      expected = {
        ldk = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/ldk-server-regtest: /var/lib/ldk-server-regtest must be outside it, ideally on another disk."
        ];
        ldkChild = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/ldk-server-regtest: /var/lib/ldk-server-regtest/sub must be outside it, ideally on another disk."
        ];
        ldkAutoPw = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/ldk-server-regtest-rpc-password: /var/lib/ldk-server-regtest-rpc-password must be outside it, ideally on another disk."
        ];
        ldkAutoPwPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/ldk-server-regtest-rpc-password: /var/lib/private/ldk-server-regtest-rpc-password must be outside it, ideally on another disk."
        ];
        ldkManualPwAllowed = [ ];
        ldkManualPwPrivateAllowed = [ ];
        esplora = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/esplora-regtest: /var/lib/esplora-regtest must be outside it, ideally on another disk."
        ];
        esploraPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/esplora-regtest: /var/lib/private/esplora-regtest must be outside it, ideally on another disk."
        ];
        fulcrum = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/fulcrum-regtest: /var/lib/fulcrum-regtest must be outside it, ideally on another disk."
        ];
        fulcrumPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/fulcrum-regtest: /var/lib/private/fulcrum-regtest must be outside it, ideally on another disk."
        ];
        regtestPayer = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/regtest-payer: /var/lib/regtest-payer must be outside it, ideally on another disk."
        ];
        regtestPayerPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/regtest-payer: /var/lib/private/regtest-payer must be outside it, ideally on another disk."
        ];
        bitcoindData = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/bitcoind-regtest: /var/lib/bitcoind-regtest must be outside it, ideally on another disk."
        ];
        bitcoindBlocks = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /mnt/blocks: /mnt/blocks must be outside it, ideally on another disk."
        ];
        bitcoindBlocksTrailingSlash = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /mnt/blocks/: /mnt/blocks/vss must be outside it, ideally on another disk."
        ];
        bitcoindBlocksNormalized = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /mnt//tmp/../blocks/.: /mnt/blocks/vss must be outside it, ideally on another disk."
        ];
        bitcoindBlocksRoot = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /: /mnt/backup/vss must be outside it, ideally on another disk."
        ];
        rgsBlocks = [
          "services.tender-stack.rgs.regtest.backup.directory overlaps /mnt/blocks: /mnt/blocks must be outside it, ideally on another disk."
        ];
        rgsLdk = [
          "services.tender-stack.rgs.regtest.backup.directory overlaps /var/lib/ldk-server-regtest: /var/lib/ldk-server-regtest must be outside it, ideally on another disk."
        ];
        vmagent = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/tender-stack-vmagent: /var/lib/tender-stack-vmagent must be outside it, ideally on another disk."
        ];
        vmagentPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/tender-stack-vmagent: /var/lib/private/tender-stack-vmagent must be outside it, ideally on another disk."
        ];
        relayAutoKey = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/tender-stack-relay: /var/lib/tender-stack-relay must be outside it, ideally on another disk."
        ];
        relayAutoKeyPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/tender-stack-relay: /var/lib/private/tender-stack-relay must be outside it, ideally on another disk."
        ];
        relayManualKeyAllowed = [ ];
        relayClientAutoKey = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/tender-stack-relay-client: /var/lib/tender-stack-relay-client must be outside it, ideally on another disk."
        ];
        relayClientAutoKeyPrivate = [
          "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/private/tender-stack-relay-client: /var/lib/private/tender-stack-relay-client must be outside it, ideally on another disk."
        ];
        relayClientManualKeyAllowed = [ ];
        s3SkipsOverlap = [ ];
      };
    };
    testAllNetworksNetworkSets = {
      expr = lib.mapAttrs (name: _: lib.attrNames allNetworks.options.services.tender-stack.${name}) {
        bitcoind = null;
        esplora = null;
        fulcrum = null;
        rgs = null;
        ldk-server = null;
        vss-server = null;
      };
      expected = {
        bitcoind = [
          "mainnet"
          "mutinynet"
          "regtest"
          "signet"
          "testnet4"
        ];
        esplora = [
          "mainnet"
          "mutinynet"
          "regtest"
          "signet"
          "testnet4"
        ];
        fulcrum = [
          "mainnet"
          "mutinynet"
          "regtest"
          "signet"
          "testnet4"
        ];
        rgs = [
          "mainnet"
          "mutinynet"
          "regtest"
          "signet"
        ];
        ldk-server = [
          "mutinynet"
          "regtest"
          "signet"
          "testnet4"
        ];
        vss-server = [
          "mainnet"
          "mutinynet"
          "regtest"
          "signet"
          "testnet4"
        ];
      };
    };
    testAllNetworksUnitsAndUsers = {
      expr = {
        missingUnits = lib.filter (u: !(allSvcs ? ${u})) expectedUnits;
        duplicateStateDirs = builtins.length allStateDirs != builtins.length (lib.unique allStateDirs);
        duplicateUsers =
          builtins.length actualStaticUsers != builtins.length (lib.unique actualStaticUsers);
        missingUsers = lib.filter (u: !(allNetworks.config.users.users ? ${u})) actualStaticUsers;
        userCount = builtins.length actualStaticUsers;
        allUsersNonEmpty = lib.all (u: builtins.isString u && u != "") actualStaticUsers;
      };
      expected = {
        missingUnits = [ ];
        duplicateStateDirs = false;
        duplicateUsers = false;
        missingUsers = [ ];
        userCount = 27;
        allUsersNonEmpty = true;
      };
    };
    testAllNetworksRgsSignetEnv = {
      expr = {
        network = allSvcs.rgs-signet.environment.RAPID_GOSSIP_SYNC_SERVER_NETWORK;
        restPort = allSvcs.rgs-signet.environment.BITCOIN_REST_PORT;
      };
      expected = {
        network = "signet";
        restPort = "58332";
      };
    };
    testRgsSnapshotPruningPassthru = {
      expr = {
        package = self.packages.${system}.rapid-gossip-sync-server.tender-stack.snapshotPruning or false;
        overlay = overlaid.tender-stack.rapid-gossip-sync-server.tender-stack.snapshotPruning or false;
        packageDual = self.packages.${system}.rapid-gossip-sync-server.tender-stack.dualEndpoints or false;
        overlayDual = overlaid.tender-stack.rapid-gossip-sync-server.tender-stack.dualEndpoints or false;
        packageConfigurableInterval =
          self.packages.${system}.rapid-gossip-sync-server.tender-stack.configurableInterval or false;
        overlayConfigurableInterval =
          overlaid.tender-stack.rapid-gossip-sync-server.tender-stack.configurableInterval or false;
        packageUtxoSpentnessCheck =
          self.packages.${system}.rapid-gossip-sync-server.tender-stack.utxoSpentnessCheck or false;
        overlayUtxoSpentnessCheck =
          overlaid.tender-stack.rapid-gossip-sync-server.tender-stack.utxoSpentnessCheck or false;
      };
      expected = {
        package = true;
        overlay = true;
        packageDual = true;
        overlayDual = true;
        packageConfigurableInterval = true;
        overlayConfigurableInterval = true;
        packageUtxoSpentnessCheck = true;
        overlayUtxoSpentnessCheck = true;
      };
    };
  };

  allPortSpecs =
    let
      bitcoindExecs = lib.mapAttrs (n: _: allSvcs."bitcoind-${n}".serviceConfig.ExecStart) {
        mainnet = null;
        regtest = null;
        mutinynet = null;
        testnet4 = null;
        signet = null;
      };
      esploraExecs = lib.mapAttrs (n: _: allSvcs."esplora-${n}".serviceConfig.ExecStart) {
        mainnet = null;
        regtest = null;
        mutinynet = null;
        testnet4 = null;
        signet = null;
      };
      fulcrumConfs =
        lib.mapAttrs
          (n: _: builtins.elemAt (lib.splitString " " allSvcs."fulcrum-${n}".serviceConfig.ExecStart) 1)
          {
            mainnet = null;
            regtest = null;
            mutinynet = null;
            testnet4 = null;
            signet = null;
          };
      rgsConfs =
        lib.mapAttrs (n: _: lib.last (lib.splitString " " allSvcs."rgs-${n}-http".serviceConfig.ExecStart))
          {
            mainnet = null;
            regtest = null;
            mutinynet = null;
            signet = null;
          };
      ldkStarts = lib.mapAttrs (n: _: allSvcs."ldk-server-${n}".serviceConfig.ExecStart) {
        regtest = null;
        mutinynet = null;
        testnet4 = null;
        signet = null;
      };
      vssBinds = lib.mapAttrs (n: _: allSvcs."vss-server-${n}".environment.VSS_BIND_ADDRESS) {
        mainnet = null;
        regtest = null;
        mutinynet = null;
        testnet4 = null;
        signet = null;
      };
      payerConf = lib.last (lib.splitString " " allSvcs.regtest-payer.serviceConfig.ExecStart);
    in
    ''
      set -euo pipefail
      ports_file=$(mktemp)

      add_port() {
        local label=$1 port=$2
        [[ $port =~ ^[0-9]+$ ]] || { echo "invalid port for $label: $port" >&2; exit 1; }
        echo "$port $label" >> "$ports_file"
      }

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: exec: ''
          line=${lib.escapeShellArg exec}
          port=$(printf '%s\n' "$line" | grep -oE -- '-rpcport=[0-9]+' | cut -d= -f2)
          add_port "bitcoind-${n}-rpc" "$port"
          p2p=$(printf '%s\n' "$line" | grep -oE -- '-port=[0-9]+' | cut -d= -f2)
          add_port "bitcoind-${n}-p2p" "$p2p"
          add_port "bitcoind-${n}-onion" "$((p2p + 1))"
          printf '%s\n' "$line" | grep -qE -- '(^|[[:space:]])-listen=1([[:space:]\\]|$)'
          printf '%s\n' "$line" | grep -qE -- '(^|[[:space:]])-listenonion=0([[:space:]\\]|$)'
        '') bitcoindExecs
      )}

      printf '%s\n' ${lib.escapeShellArg bitcoindExecs.testnet4} | grep -qE -- '(^|[[:space:]])-testnet4([[:space:]]|$)'
      printf '%s\n' ${lib.escapeShellArg bitcoindExecs.testnet4} | grep -qE -- '(^|[[:space:]])-rpcport=48332([[:space:]\\]|$)'
      printf '%s\n' ${lib.escapeShellArg bitcoindExecs.signet} | grep -qE -- '(^|[[:space:]])-signet([[:space:]]|$)'
      printf '%s\n' ${lib.escapeShellArg bitcoindExecs.signet} | grep -qE -- '(^|[[:space:]])-rpcport=58332([[:space:]\\]|$)'

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: exec: ''
          line=${lib.escapeShellArg exec}
          port=$(printf '%s\n' "$line" | grep -oE -- '--http-addr=[^ ]+' | sed 's/.*://')
          add_port "esplora-${n}-http" "$port"
          port=$(printf '%s\n' "$line" | grep -oE -- '--monitoring-addr=[^ ]+' | sed 's/.*://')
          add_port "esplora-${n}-monitoring" "$port"
        '') esploraExecs
      )}

      printf '%s\n' ${lib.escapeShellArg esploraExecs.testnet4} | grep -qF -- '--network=testnet4'
      printf '%s\n' ${lib.escapeShellArg esploraExecs.testnet4} | grep -qF -- '--daemon-rpc-addr=127.0.0.1:48332'
      printf '%s\n' ${lib.escapeShellArg esploraExecs.testnet4} | grep -qF -- '--http-addr=127.0.0.1:3004'
      printf '%s\n' ${lib.escapeShellArg esploraExecs.signet} | grep -qF -- '--network=signet'
      printf '%s\n' ${lib.escapeShellArg esploraExecs.signet} | grep -qF -- '--daemon-rpc-addr=127.0.0.1:58332'
      printf '%s\n' ${lib.escapeShellArg esploraExecs.signet} | grep -qF -- '--http-addr=127.0.0.1:3005'

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: conf: ''
          port=$(sed -n 's/^tcp = .*:\([0-9][0-9]*\)$/\1/p' ${conf})
          add_port "fulcrum-${n}-tcp" "$port"
        '') fulcrumConfs
      )}

      grep -qx 'bitcoind = 127.0.0.1:48332' ${fulcrumConfs.testnet4}
      grep -qx 'tcp = 127.0.0.1:40001' ${fulcrumConfs.testnet4}
      grep -qx 'bitcoind = 127.0.0.1:58332' ${fulcrumConfs.signet}
      grep -qx 'tcp = 127.0.0.1:60601' ${fulcrumConfs.signet}

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: conf: ''
          port=$(sed -n 's/^[[:space:]]*listen .*:\([0-9][0-9]*\);$/\1/p' ${conf})
          add_port "rgs-${n}-http" "$port"
        '') rgsConfs
      )}

      grep -qF 'listen 127.0.0.1:58011;' ${rgsConfs.signet}

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: start: ''
          conf=$(awk '/^exec / { print $NF }' ${start})
          p2p=$(sed -n 's/^listening_addresses = \[".*:\([0-9][0-9]*\)"\]$/\1/p' "$conf")
          grpc=$(sed -n 's/^grpc_service_address = ".*:\([0-9][0-9]*\)"$/\1/p' "$conf")
          add_port "ldk-server-${n}-p2p" "$p2p"
          add_port "ldk-server-${n}-grpc" "$grpc"
        '') ldkStarts
      )}

      t4conf=$(awk '/^exec / { print $NF }' ${ldkStarts.testnet4})
      grep -qx 'network = "testnet4"' "$t4conf"
      grep -qx 'listening_addresses = \["127.0.0.1:49735"\]' "$t4conf"
      grep -qx 'grpc_service_address = "127.0.0.1:43536"' "$t4conf"
      grep -qx 'rpc_address = "127.0.0.1:48332"' "$t4conf"

      sgconf=$(awk '/^exec / { print $NF }' ${ldkStarts.signet})
      grep -qx 'network = "signet"' "$sgconf"
      grep -qx 'listening_addresses = \["127.0.0.1:59735"\]' "$sgconf"
      grep -qx 'grpc_service_address = "127.0.0.1:53536"' "$sgconf"
      grep -qx 'rpc_address = "127.0.0.1:58332"' "$sgconf"

      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (n: bind: ''
          port=$(printf '%s\n' ${lib.escapeShellArg bind} | sed 's/.*://')
          add_port "vss-server-${n}-http" "$port"
        '') vssBinds
      )}

      lsp_fwd=$(printf '%s\n' ${lib.escapeShellArg allSvcs.regtest-lsp-grpc.serviceConfig.ExecStart} | grep -oE 'TCP-LISTEN:[0-9]+' | cut -d: -f2)
      payer_fwd=$(printf '%s\n' ${lib.escapeShellArg allSvcs.regtest-payer-grpc.serviceConfig.ExecStart} | grep -oE 'TCP-LISTEN:[0-9]+' | cut -d: -f2)
      payer_p2p=$(sed -n 's/^listening_addresses = \[".*:\([0-9][0-9]*\)"\]$/\1/p' ${payerConf})
      payer_grpc=$(sed -n 's/^grpc_service_address = ".*:\([0-9][0-9]*\)"$/\1/p' ${payerConf})
      add_port "regtest-lsp-grpc" "$lsp_fwd"
      add_port "regtest-payer-grpc-fwd" "$payer_fwd"
      add_port "regtest-payer-p2p" "$payer_p2p"
      add_port "regtest-payer-grpc" "$payer_grpc"
      port=$(printf '%s\n' ${lib.escapeShellArg allSvcs.tender-stack-node-exporter.serviceConfig.ExecStart} | grep -oE -- '--web.listen-address=[^" ]+' | sed 's/.*://')
      add_port "tender-stack-node-exporter" "$port"
      port=$(printf '%s\n' ${lib.escapeShellArg allSvcs.tender-stack-vmagent.serviceConfig.ExecStart} | grep -oE -- '-httpListenAddr=[^" ]+' | sed 's/.*://')
      add_port "tender-stack-vmagent" "$port"

      grep -qx 'listening_addresses = \["127.0.0.1:29735"\]' ${payerConf}
      grep -qx 'grpc_service_address = "127.0.0.1:23536"' ${payerConf}
      [ "$lsp_fwd" = "13537" ]
      [ "$payer_fwd" = "23537" ]

      total=$(wc -l < "$ports_file")
      unique=$(awk '{ print $1 }' "$ports_file" | sort -u | wc -l)
      if [ "$total" -ne 53 ] || [ "$unique" -ne 53 ]; then
        echo "expected 53 unique TCP ports, got total=$total unique=$unique" >&2
        sort -n "$ports_file" >&2
        exit 1
      fi

      reserved_spec=${
        lib.escapeShellArg allNetworks.config.boot.kernel.sysctl."net.ipv4.ip_local_reserved_ports"
      }
      expanded_reserved=$(mktemp)
      IFS=',' read -ra tokens <<< "$reserved_spec"
      for token in "''${tokens[@]}"; do
        if [[ $token == *-* ]]; then
          seq "''${token%-*}" "''${token#*-}" >> "$expanded_reserved"
        else
          echo "$token" >> "$expanded_reserved"
        fi
      done
      # Exclude bitcoind-*-onion (not bound because -listenonion=0).
      expected_reserved=$(mktemp)
      awk '$2 !~ /-onion$/ { print $1 }' "$ports_file" | sort -nu > "$expected_reserved"
      sort -nu "$expanded_reserved" | diff -u "$expected_reserved" -

      if grep -qF 'system = "x86_64-linux"' ${../templates/default/flake.nix}; then
        echo "templates/default/flake.nix still hardcodes x86_64-linux" >&2
        exit 1
      fi

      export XDG_STATE_HOME="$TMPDIR/state"
      out_default=$(${lib.getExe templateVmStub} 2> err_default)
      [ "$out_default" = $'QEMU_NET_OPTS=\nARGS=' ] || { echo "$out_default"; exit 1; }
      [ ! -s err_default ] || { cat err_default; exit 1; }

      expected_fwd="hostfwd=tcp:127.0.0.1:3003-:3003,hostfwd=tcp:127.0.0.1:38080-:38080,hostfwd=tcp:127.0.0.1:38011-:38011,hostfwd=tcp:127.0.0.1:39735-:39735"
      out_exposed=$(${lib.getExe templateVmStub} --expose-loopback 2> err_exposed)
      [ "$out_exposed" = "$(printf 'QEMU_NET_OPTS=%s\nARGS=' "$expected_fwd")" ] || { echo "$out_exposed"; exit 1; }
      for banned in 0.0.0.0 38332 33536 443; do
        if printf '%s\n' "$out_exposed" | grep -qF "$banned"; then
          echo "unexpected token $banned in $out_exposed" >&2
          exit 1
        fi
      done
      for p in 3003 38080 38011 39735; do
        grep -qF "127.0.0.1:$p" err_exposed || { cat err_exposed; exit 1; }
      done

      out_merged=$(QEMU_NET_OPTS="restrict=on," ${lib.getExe templateVmStub} --expose-loopback -- -m 4096 2> /dev/null)
      [ "$out_merged" = "$(printf 'QEMU_NET_OPTS=restrict=on,%s\nARGS=-m 4096' "$expected_fwd")" ] || { echo "$out_merged"; exit 1; }

      expected_proxy_fwd="hostfwd=tcp:127.0.0.1:38080-:38080,hostfwd=tcp:127.0.0.1:38011-:38011,hostfwd=tcp:127.0.0.1:39735-:39735,hostfwd=tcp:127.0.0.1:8443-:443"
      out_proxy=$(${lib.getExe templateProxyVmStub} --expose-loopback 2> err_proxy)
      [ "$out_proxy" = "$(printf 'QEMU_NET_OPTS=%s\nARGS=' "$expected_proxy_fwd")" ] || { echo "$out_proxy"; exit 1; }
      grep -qF "127.0.0.1:8443" err_proxy || { cat err_proxy; exit 1; }
    '';
in
pkgs.runCommand "flake-assertions" { } (
  if wrong == [ ] then
    allPortSpecs + "\ntouch $out\n"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
