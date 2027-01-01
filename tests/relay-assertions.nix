# Spec: specs/architecture.md: VPS ingress relay assertions, option validation, HAProxy config generation, nftables ruleset validation, and systemd hardening, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  pubA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
  pubB = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=";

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
        a: !a.assertion && lib.hasPrefix "services.tender-stack.relay" a.message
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

  minimalRelay = {
    services.tender-stack.relay = {
      enable = true;
      firewall.interfaces = [ "eth0" ];
      tunnels.origin = {
        publicKey = pubA;
        address = "10.100.0.2";
        sniNames = [
          "Esplora.Example.Test"
          "vss.example.test"
        ];
        tcpForwards = [
          {
            listenPort = 39735;
            targetPort = 39735;
          }
          {
            listenPort = 39736;
            targetPort = 39735;
            enableIPv6 = true;
            maxConnsPerIp = 2;
            maxConnsPerIPv6Prefix48 = 3;
            ipv6MaxConns = 16;
          }
        ];
      };
    };
  };

  emptyTunnelsCfg = eval {
    services.tender-stack.relay.enable = true;
  };

  fullCfg = eval minimalRelay;

  closedWithTunnelsCfg = eval (
    lib.recursiveUpdate minimalRelay {
      services.tender-stack.relay.firewall.interfaces = [ ];
    }
  );

  networkdCfg = eval (
    lib.recursiveUpdate minimalRelay {
      networking.useNetworkd = true;
    }
  );

  manualKeyCfg = eval (
    lib.recursiveUpdate minimalRelay {
      services.tender-stack.relay.tunnel.privateKeyFile = "/run/secrets/relay-wg.key";
    }
  );

  ipv4OnlyCfg = eval (
    lib.recursiveUpdate minimalRelay {
      services.tender-stack.relay.enableIPv6 = false;
    }
  );

  v4v6TunnelNamesCfg = eval {
    services.tender-stack.relay = {
      enable = true;
      firewall.interfaces = [ "eth0" ];
      tunnels = {
        v4 = {
          publicKey = pubA;
          address = "10.100.0.2";
          sniNames = [ "v4.example.test" ];
        };
        v6 = {
          publicKey = pubB;
          address = "10.100.0.3";
          sniNames = [ "v6.example.test" ];
        };
      };
    };
  };

  haproxyCfgOf = cfg: cfg.environment.etc."haproxy.cfg".source;

  extractChain =
    tableContent: chainName:
    let
      parts = lib.splitString "chain ${chainName} {" tableContent;
    in
    if builtins.length parts < 2 then
      ""
    else
      builtins.head (lib.splitString "\n}" (builtins.elemAt parts 1));

  fullTable = fullCfg.networking.nftables.tables.tender-stack-relay.content;
  fullInputChain = extractChain fullTable "input";
  fullForwardChain = extractChain fullTable "forward";
  fullOutputChain = extractChain fullTable "output";

  wrong = lib.runTests {
    testOffByDefault = {
      expr =
        let
          cfg = eval { };
        in
        {
          enabled = cfg.services.tender-stack.relay.enable;
          haproxy = cfg.services.haproxy.enable;
          hasTable = cfg.networking.nftables.tables ? tender-stack-relay;
          hasUnit = cfg.systemd.services ? tender-stack-relay-wg;
          hasKeyUnit = cfg.systemd.services ? tender-stack-relay-key;
          hasNetwork = cfg.systemd.network.networks ? "10-tender-stack-relay";
          hasPubkey = lib.any (
            p: lib.getName p == "tender-stack-relay-pubkey"
          ) cfg.environment.systemPackages;
        };
      expected = {
        enabled = false;
        haproxy = false;
        hasTable = false;
        hasUnit = false;
        hasKeyUnit = false;
        hasNetwork = false;
        hasPubkey = false;
      };
    };

    testEmptyTunnelsValidForBootstrap = {
      expr = {
        failed = failing { services.tender-stack.relay.enable = true; };
        inherit (emptyTunnelsCfg) warnings;
        haproxy = emptyTunnelsCfg.services.haproxy.enable;
        nftables = emptyTunnelsCfg.networking.nftables.enable;
        logRefused = emptyTunnelsCfg.networking.firewall.logRefusedConnections;
        logPackets = emptyTunnelsCfg.networking.firewall.logRefusedPackets;
        logRpDrops = emptyTunnelsCfg.networking.firewall.logReversePathDrops;
        syncookies = emptyTunnelsCfg.boot.kernel.sysctl."net.ipv4.tcp_syncookies";
        hasOutputDrop = lib.hasInfix "ip daddr {" emptyTunnelsCfg.networking.nftables.tables.tender-stack-relay.content;
        openedInterfaces = emptyTunnelsCfg.networking.firewall.interfaces;
      };
      expected = {
        failed = [ ];
        warnings = [ ];
        haproxy = true;
        nftables = true;
        logRefused = false;
        logPackets = false;
        logRpDrops = false;
        syncookies = 1;
        hasOutputDrop = false;
        openedInterfaces = { };
      };
    };

    testClosedFirewallWarningWithTunnels = {
      expr = closedWithTunnelsCfg.warnings;
      expected = [
        "services.tender-stack.relay.tunnels is configured with firewall.managed = true, but services.tender-stack.relay.firewall.interfaces is empty; inbound UDP and TCP relay traffic will remain blocked until firewall.interfaces names the public NIC."
      ];
    };

    testFullConfigWiring = {
      expr = {
        failed = failing minimalRelay;
        inherit (fullCfg) warnings;
        tcpPorts = fullCfg.networking.firewall.interfaces.eth0.allowedTCPPorts;
        udpPorts = fullCfg.networking.firewall.interfaces.eth0.allowedUDPPorts;
        dhcpcdDeny = fullCfg.networking.dhcpcd.denyInterfaces;
        hasKeyUnit = fullCfg.systemd.services ? tender-stack-relay-key;
        wgRequiresNftables = lib.elem "nftables.service" fullCfg.systemd.services.tender-stack-relay-wg.requires;
        wgAfterNetworkOnline = lib.elem "network-online.target" fullCfg.systemd.services.tender-stack-relay-wg.after;
        wgWantsNetworkOnline = lib.elem "network-online.target" fullCfg.systemd.services.tender-stack-relay-wg.wants;
        wgAfterScriptedAddrs =
          let
            scriptedCfg = eval (
              lib.recursiveUpdate minimalRelay {
                networking.interfaces.eth0.ipv4.addresses = [
                  {
                    address = "198.51.100.1";
                    prefixLength = 24;
                  }
                ];
              }
            );
          in
          lib.elem "network-addresses-eth0.service" scriptedCfg.systemd.services.tender-stack-relay-wg.after;
        wgNoScriptedAddrsUnderNetworkd =
          !(lib.any (lib.hasPrefix "network-addresses-") networkdCfg.systemd.services.tender-stack-relay-wg.after);
        inputEstablished = lib.hasInfix ''iifname "wg-relay" ct state established,related accept'' fullInputChain;
        inputDrop = lib.hasInfix ''iifname "wg-relay" drop'' fullInputChain;
        forwardPolicyDrop = lib.hasInfix "policy drop;" fullForwardChain;
        outputDrop = lib.hasInfix ''oifname != "wg-relay" ip daddr { 10.100.0.2 } counter drop'' fullOutputChain;
        haproxyAfter = lib.elem "tender-stack-relay-wg.service" fullCfg.systemd.services.haproxy.after;
        haproxyReloadTriggersMatch =
          fullCfg.systemd.services.haproxy.reloadTriggers == [ (haproxyCfgOf fullCfg) ];
        haproxyReloadTriggersChange =
          fullCfg.systemd.services.haproxy.reloadTriggers
          != emptyTunnelsCfg.systemd.services.haproxy.reloadTriggers;
        hasHardStopAfter = lib.hasInfix "hard-stop-after 30s" fullCfg.services.haproxy.config;
        haproxyCaps = fullCfg.systemd.services.haproxy.serviceConfig.CapabilityBoundingSet;
        haproxyFamilies = fullCfg.systemd.services.haproxy.serviceConfig.RestrictAddressFamilies;
        haproxyAllowsChroot = lib.elem "chroot" fullCfg.systemd.services.haproxy.serviceConfig.SystemCallFilter;
        hasWireguardTools = lib.any (
          p: lib.getName p == "wireguard-tools"
        ) fullCfg.environment.systemPackages;
        wgCredential = fullCfg.systemd.services.tender-stack-relay-wg.serviceConfig.LoadCredential;
        wgCaps = fullCfg.systemd.services.tender-stack-relay-wg.serviceConfig.CapabilityBoundingSet;
        wgFamilies = fullCfg.systemd.services.tender-stack-relay-wg.serviceConfig.RestrictAddressFamilies;
        wgDynamic = fullCfg.systemd.services.tender-stack-relay-wg.serviceConfig.DynamicUser;
        keyStateDir = fullCfg.systemd.services.tender-stack-relay-key.serviceConfig.StateDirectory;
        keyStateMode = fullCfg.systemd.services.tender-stack-relay-key.serviceConfig.StateDirectoryMode;
        hasNetworkdUnmanaged =
          networkdCfg.systemd.network.networks."10-tender-stack-relay".linkConfig.Unmanaged;
        hasNetworkdName = networkdCfg.systemd.network.networks."10-tender-stack-relay".matchConfig.Name;
        noNetworkdWhenOff = fullCfg.systemd.network.networks ? "10-tender-stack-relay";
        manualNoKeyUnit = manualKeyCfg.systemd.services ? tender-stack-relay-key;
        manualCredential = manualKeyCfg.systemd.services.tender-stack-relay-wg.serviceConfig.LoadCredential;
        hasV6Https = lib.hasInfix "bind [::]:443 v6only" fullCfg.services.haproxy.config;
        noV6HttpsWhenOff = lib.hasInfix "bind [::]:443 v6only" ipv4OnlyCfg.services.haproxy.config;
        hasV4V6 = lib.hasInfix "v4v6" fullCfg.services.haproxy.config;
        hasProxyV2OnHttps = lib.hasInfix "10.100.0.2:443 source 10.100.0.1 send-proxy-v2" fullCfg.services.haproxy.config;
        noProxyV2OnP2p = lib.hasInfix "10.100.0.2:39735 source 10.100.0.1\n" fullCfg.services.haproxy.config;
        hasP48Table = lib.hasInfix "track-sc1 src,ipmask(32,48) table tcp-origin-39736-v6-p48" fullCfg.services.haproxy.config;
      };
      expected = {
        failed = [ ];
        warnings = [ ];
        tcpPorts = [
          443
          39735
          39736
        ];
        udpPorts = [ 51820 ];
        dhcpcdDeny = [ "wg-relay" ];
        hasKeyUnit = true;
        wgRequiresNftables = true;
        wgAfterNetworkOnline = true;
        wgWantsNetworkOnline = true;
        wgAfterScriptedAddrs = true;
        wgNoScriptedAddrsUnderNetworkd = true;
        inputEstablished = true;
        inputDrop = true;
        forwardPolicyDrop = true;
        outputDrop = true;
        haproxyAfter = true;
        haproxyReloadTriggersMatch = true;
        haproxyReloadTriggersChange = true;
        hasHardStopAfter = true;
        haproxyCaps = [ "CAP_NET_BIND_SERVICE" ];
        haproxyFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        haproxyAllowsChroot = true;
        hasWireguardTools = true;
        wgCredential = "wg-private-key:/var/lib/tender-stack-relay/wireguard.key";
        wgCaps = [ "CAP_NET_ADMIN" ];
        wgFamilies = [ "AF_NETLINK" ];
        wgDynamic = true;
        keyStateDir = "tender-stack-relay";
        keyStateMode = "0700";
        hasNetworkdUnmanaged = true;
        hasNetworkdName = "wg-relay";
        noNetworkdWhenOff = false;
        manualNoKeyUnit = false;
        manualCredential = "wg-private-key:/run/secrets/relay-wg.key";
        hasV6Https = true;
        noV6HttpsWhenOff = false;
        hasV4V6 = false;
        hasProxyV2OnHttps = true;
        noProxyV2OnP2p = true;
        hasP48Table = true;
      };
    };

    testNftablesAndFirewallLogging = {
      expr = {
        noNftables = failing {
          networking.nftables.enable = false;
          services.tender-stack.relay.enable = true;
        };
        logRefused = failing {
          networking.firewall.logRefusedConnections = true;
          services.tender-stack.relay.enable = true;
        };
        logPackets = failing {
          networking.firewall.logRefusedPackets = true;
          services.tender-stack.relay.enable = true;
        };
        logRpDrops = failing {
          networking.firewall.logReversePathDrops = true;
          services.tender-stack.relay.enable = true;
        };
      };
      expected = {
        noNftables = [
          "services.tender-stack.relay requires networking.nftables.enable = true for mandatory tunnel isolation and off-tunnel PROXY leak prevention: enable networking.nftables."
        ];
        logRefused = [
          "services.tender-stack.relay requires networking.firewall.logRefusedConnections, logRefusedPackets, and logReversePathDrops to be false so the relay does not log client IP addresses: set all three to false."
        ];
        logPackets = [
          "services.tender-stack.relay requires networking.firewall.logRefusedConnections, logRefusedPackets, and logReversePathDrops to be false so the relay does not log client IP addresses: set all three to false."
        ];
        logRpDrops = [
          "services.tender-stack.relay requires networking.firewall.logRefusedConnections, logRefusedPackets, and logReversePathDrops to be false so the relay does not log client IP addresses: set all three to false."
        ];
      };
    };

    testInterfaceAndSshLockoutGuards = {
      expr = {
        publicNicInterface = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "wg-pub";
            firewall.interfaces = [ "wg-pub" ];
          };
        };
        existingInterface = failing {
          networking.interfaces.wg0.useDHCP = false;
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "wg0";
          };
        };
        existingWireguard = failing {
          networking.wireguard.interfaces.wg0.privateKeyFile = "/run/secrets/wg0.key";
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "wg0";
          };
        };
        existingWgQuick = failing {
          networking.wg-quick.interfaces.wg0.privateKeyFile = "/run/secrets/wg0.key";
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "wg0";
          };
        };
        existingNetdev = failing {
          systemd.network.netdevs."20-wg0".netdevConfig = {
            Kind = "wireguard";
            Name = "wg0";
          };
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "wg0";
          };
        };
        sshPort443 = failing {
          services.openssh = {
            enable = true;
            ports = [ 443 ];
          };
          services.tender-stack.relay.enable = true;
        };
        sshPortForward = failing {
          services.openssh.enable = true;
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = pubA;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 22;
                  targetPort = 9735;
                }
              ];
            };
          };
        };
        sshListenAddressPort = failing {
          services.openssh = {
            enable = true;
            listenAddresses = [
              {
                addr = "0.0.0.0";
                port = 2222;
              }
            ];
          };
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = pubA;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 2222;
                  targetPort = 9735;
                }
              ];
            };
          };
        };
        sshPort443AndForward = failing {
          services.openssh = {
            enable = true;
            ports = [
              443
              2222
            ];
          };
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = pubA;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 2222;
                  targetPort = 9735;
                }
              ];
            };
          };
        };
        wgPortWireguard = failing {
          networking.wireguard.interfaces.wg0 = {
            listenPort = 51820;
            privateKeyFile = "/run/secrets/wg0.key";
          };
          services.tender-stack.relay.enable = true;
        };
        wgPortWgQuick = failing {
          networking.wg-quick.interfaces.wg0 = {
            listenPort = 51820;
            privateKeyFile = "/run/secrets/wg0.key";
          };
          services.tender-stack.relay.enable = true;
        };
        wgPortNetdev = failing {
          systemd.network.netdevs."20-wg0" = {
            netdevConfig = {
              Kind = "wireguard";
              Name = "wg0";
            };
            wireguardConfig.ListenPort = 51820;
          };
          services.tender-stack.relay.enable = true;
        };
      };
      expected = {
        publicNicInterface = [
          "services.tender-stack.relay.tunnel.interface (wg-pub) cannot appear in services.tender-stack.relay.firewall.interfaces (that would drop all new inbound traffic on that interface): set tunnel.interface to a dedicated WireGuard name such as wg-relay."
        ];
        existingInterface = [
          "services.tender-stack.relay.tunnel.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        existingWireguard = [
          "services.tender-stack.relay.tunnel.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        existingWgQuick = [
          "services.tender-stack.relay.tunnel.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        existingNetdev = [
          "services.tender-stack.relay.tunnel.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        sshPort443 = [
          "services.tender-stack.relay TCP port(s) 443 collide with services.openssh (ports or listenAddresses): move SSH to another port (confirm access on the new port before closing the current session)."
        ];
        sshPortForward = [
          "services.tender-stack.relay TCP port(s) 22 collide with services.openssh (ports or listenAddresses): move SSH to another port (confirm access on the new port first) or change tcpForwards listenPort."
        ];
        sshListenAddressPort = [
          "services.tender-stack.relay TCP port(s) 2222 collide with services.openssh (ports or listenAddresses): move SSH to another port (confirm access on the new port first) or change tcpForwards listenPort."
        ];
        sshPort443AndForward = [
          "services.tender-stack.relay TCP port(s) 443, 2222 collide with services.openssh (ports or listenAddresses): move SSH off port 443 (confirm access on the new port before closing the current session) and resolve any colliding tcpForwards listenPort."
        ];
        wgPortWireguard = [
          "services.tender-stack.relay.tunnel.port (51820) collides with an existing WireGuard listener (networking.wireguard.interfaces.wg0): choose a distinct UDP port in services.tender-stack.relay.tunnel.port."
        ];
        wgPortWgQuick = [
          "services.tender-stack.relay.tunnel.port (51820) collides with an existing WireGuard listener (networking.wg-quick.interfaces.wg0): choose a distinct UDP port in services.tender-stack.relay.tunnel.port."
        ];
        wgPortNetdev = [
          "services.tender-stack.relay.tunnel.port (51820) collides with an existing WireGuard listener (systemd.network.netdevs.20-wg0): choose a distinct UDP port in services.tender-stack.relay.tunnel.port."
        ];
      };
    };

    testManagedFirewallAssertions = {
      expr = {
        noFirewall = failing {
          networking.firewall.enable = false;
          services.tender-stack.relay.enable = true;
        };
        unmanagedWithInterfaces = failing {
          networking.firewall.enable = false;
          services.tender-stack.relay = {
            enable = true;
            firewall = {
              managed = false;
              interfaces = [ "eth0" ];
            };
          };
        };
        unmanagedClean = failing {
          networking.firewall.enable = false;
          services.tender-stack.relay = {
            enable = true;
            firewall.managed = false;
          };
        };
      };
      expected = {
        noFirewall = [
          "services.tender-stack.relay has firewall.managed = true, but networking.firewall.enable is false: enable networking.firewall or set services.tender-stack.relay.firewall.managed = false if an external firewall filters it."
        ];
        unmanagedWithInterfaces = [
          "services.tender-stack.relay.firewall.interfaces cannot be set while firewall.managed is false: clear interfaces or set firewall.managed = true."
        ];
        unmanagedClean = [ ];
      };
    };

    testTunnelCollisionsAndEmptyRejected = {
      expr = {
        invalidName = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels."Bad_Name" = {
              publicKey = pubA;
              address = "10.100.0.2";
              sniNames = [ "a.example.test" ];
            };
          };
        };
        emptyTunnel = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels.origin = {
              publicKey = pubA;
              address = "10.100.0.2";
            };
          };
        };
        addressMatchesRelay = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "10.100.0.1";
            tunnels.origin = {
              publicKey = pubA;
              address = "10.100.0.1";
              sniNames = [ "a.example.test" ];
            };
          };
        };
        duplicatePeerAddress = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels = {
              a = {
                publicKey = pubA;
                address = "10.100.0.2";
                sniNames = [ "a.example.test" ];
              };
              b = {
                publicKey = pubB;
                address = "10.100.0.2";
                sniNames = [ "b.example.test" ];
              };
            };
          };
        };
        duplicatePeerPubkey = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels = {
              a = {
                publicKey = pubA;
                address = "10.100.0.2";
                sniNames = [ "a.example.test" ];
              };
              b = {
                publicKey = pubA;
                address = "10.100.0.3";
                sniNames = [ "b.example.test" ];
              };
            };
          };
        };
        duplicateSniCaseInsensitive = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels = {
              a = {
                publicKey = pubA;
                address = "10.100.0.2";
                sniNames = [ "VSS.Example.Test" ];
              };
              b = {
                publicKey = pubB;
                address = "10.100.0.3";
                sniNames = [ "vss.example.test" ];
              };
            };
          };
        };
        tcpPort443 = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = pubA;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 443;
                  targetPort = 9735;
                }
              ];
            };
          };
        };
        duplicateTcpPort = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels = {
              a = {
                publicKey = pubA;
                address = "10.100.0.2";
                tcpForwards = [
                  {
                    listenPort = 9735;
                    targetPort = 9735;
                  }
                ];
              };
              b = {
                publicKey = pubB;
                address = "10.100.0.3";
                tcpForwards = [
                  {
                    listenPort = 9735;
                    targetPort = 9735;
                  }
                ];
              };
            };
          };
        };
      };
      expected = {
        invalidName = [
          "services.tender-stack.relay.tunnels names must match ^[a-z0-9][a-z0-9-]{0,31}$: rename Bad_Name using lowercase letters, digits, and hyphens."
        ];
        emptyTunnel = [
          "services.tender-stack.relay.tunnels entries must declare at least one sniNames or tcpForwards entry: add routes to or remove origin."
        ];
        addressMatchesRelay = [
          "services.tender-stack.relay.tunnels.origin peer address collides with services.tender-stack.relay.tunnel.address (10.100.0.1): assign a distinct tunnel IPv4 address on both the relay and that origin's services.tender-stack.relay-client.address."
        ];
        duplicatePeerAddress = [
          "services.tender-stack.relay.tunnels peer addresses must be unique: duplicate 10.100.0.2 (a, b); assign each tunnel a distinct address and match each origin's services.tender-stack.relay-client.address."
        ];
        duplicatePeerPubkey = [
          "services.tender-stack.relay.tunnels peer publicKeys must be unique: duplicate ${pubA} (a, b); give each origin its own WireGuard key from tender-stack-relay-client-pubkey."
        ];
        duplicateSniCaseInsensitive = [
          "services.tender-stack.relay sniNames must be unique across all tunnels (case-insensitive): duplicate vss.example.test; remove the duplicate entry from services.tender-stack.relay.tunnels.*.sniNames."
        ];
        tcpPort443 = [
          "services.tender-stack.relay tcpForwards in tunnel(s) a cannot use listenPort 443, which is reserved for HTTPS SNI passthrough: choose another listenPort."
        ];
        duplicateTcpPort = [
          "services.tender-stack.relay tcpForwards listenPorts must be unique across all tunnels: duplicate 9735; assign each forward a distinct listenPort."
        ];
      };
    };

    testCapOrderingAssertions = {
      expr = {
        httpsCap = failing {
          services.tender-stack.relay = {
            enable = true;
            https = {
              maxConns = 10;
              maxConnsPerIp = 11;
            };
          };
        };
        tcpCap = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = pubA;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 9735;
                  targetPort = 9735;
                  maxConns = 4;
                  maxConnsPerIp = 5;
                }
              ];
            };
          };
        };
        tcpV6Cap = failing {
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = pubA;
              address = "10.100.0.2";
              tcpForwards = [
                {
                  listenPort = 9735;
                  targetPort = 9735;
                  enableIPv6 = true;
                  maxConnsPerIp = 4;
                  maxConnsPerIPv6Prefix48 = 3;
                  ipv6MaxConns = 16;
                }
              ];
            };
          };
        };
      };
      expected = {
        httpsCap = [
          "services.tender-stack.relay.https.maxConnsPerIp (11) must not exceed https.maxConns (10): lower https.maxConnsPerIp or raise https.maxConns."
        ];
        tcpCap = [
          "services.tender-stack.relay tcpForwards maxConnsPerIp exceeds maxConns on a:9735 (maxConnsPerIp=5 > maxConns=4): lower maxConnsPerIp or raise maxConns."
        ];
        tcpV6Cap = [
          "services.tender-stack.relay tcpForwards with enableIPv6 = true must satisfy maxConnsPerIp <= maxConnsPerIPv6Prefix48 <= ipv6MaxConns on a:9735 (maxConnsPerIp=4, maxConnsPerIPv6Prefix48=3, ipv6MaxConns=16): raise maxConnsPerIPv6Prefix48 or ipv6MaxConns, or lower maxConnsPerIp."
        ];
      };
    };

    testTypeValidation = {
      expr = {
        badPubkeyShort = admits [ "services" "tender-stack" "relay" "tunnels" "a" "publicKey" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = "not-a-pubkey";
              address = "10.100.0.2";
              sniNames = [ "a.example.test" ];
            };
          };
        };
        badPubkeyPadBits = admits [ "services" "tender-stack" "relay" "tunnels" "a" "publicKey" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnels.a = {
              publicKey = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAB";
              address = "10.100.0.2";
              sniNames = [ "a.example.test" ];
            };
          };
        };
        mtuTooLow = admits [ "services" "tender-stack" "relay" "tunnel" "mtu" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.mtu = 1279;
          };
        };
        mtuTooHigh = admits [ "services" "tender-stack" "relay" "tunnel" "mtu" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.mtu = 1421;
          };
        };
        mtuBounds =
          admits [ "services" "tender-stack" "relay" "tunnel" "mtu" ] {
            services.tender-stack.relay = {
              enable = true;
              tunnel.mtu = 1280;
            };
          }
          && admits [ "services" "tender-stack" "relay" "tunnel" "mtu" ] {
            services.tender-stack.relay = {
              enable = true;
              tunnel.mtu = 1420;
            };
          };
        badInterfaceTooLong = admits [ "services" "tender-stack" "relay" "tunnel" "interface" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "wg-interface-too-long";
          };
        };
        badInterfaceEth0 = admits [ "services" "tender-stack" "relay" "tunnel" "interface" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "eth0";
          };
        };
        badInterfaceLo = admits [ "services" "tender-stack" "relay" "tunnel" "interface" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.interface = "lo";
          };
        };
        badTunnelZeroNet = admits [ "services" "tender-stack" "relay" "tunnel" "address" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "0.1.2.3";
          };
        };
        badTunnelLoopback = admits [ "services" "tender-stack" "relay" "tunnel" "address" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "127.0.0.1";
          };
        };
        badTunnelWildcard = admits [ "services" "tender-stack" "relay" "tunnel" "address" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "0.0.0.0";
          };
        };
        badTunnelMulticast = admits [ "services" "tender-stack" "relay" "tunnel" "address" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "224.0.0.1";
          };
        };
        badTunnelBroadcast = admits [ "services" "tender-stack" "relay" "tunnel" "address" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "255.255.255.255";
          };
        };
        badTunnelIPv6 = admits [ "services" "tender-stack" "relay" "tunnel" "address" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.address = "fd00::1";
          };
        };
        keyInStore = admits [ "services" "tender-stack" "relay" "tunnel" "privateKeyFile" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.privateKeyFile = "${pkgs.writeText "wg-key" "secret"}";
          };
        };
        keyWithPercent = admits [ "services" "tender-stack" "relay" "tunnel" "privateKeyFile" ] {
          services.tender-stack.relay = {
            enable = true;
            tunnel.privateKeyFile = "/run/secrets/%n.key";
          };
        };
      };
      expected = {
        badPubkeyShort = false;
        badPubkeyPadBits = false;
        mtuTooLow = false;
        mtuTooHigh = false;
        mtuBounds = true;
        badInterfaceTooLong = false;
        badInterfaceEth0 = false;
        badInterfaceLo = false;
        badTunnelZeroNet = false;
        badTunnelLoopback = false;
        badTunnelWildcard = false;
        badTunnelMulticast = false;
        badTunnelBroadcast = false;
        badTunnelIPv6 = false;
        keyInStore = false;
        keyWithPercent = false;
      };
    };
  };
in
if wrong != [ ] then
  throw "relay assertions: ${lib.generators.toPretty { } wrong}"
else
  pkgs.runCommand "relay-assertions"
    {
      nativeBuildInputs = [
        pkgs.haproxy
        pkgs.wireguard-tools
      ];
    }
    ''
      set -euo pipefail
      printf '%s\n' ${lib.escapeShellArgs fullCfg.systemd.services.nftables.serviceConfig.ExecStart} > /dev/null
      printf '%s\n' ${lib.escapeShellArgs emptyTunnelsCfg.systemd.services.nftables.serviceConfig.ExecStart} > /dev/null

      haproxy -c -f ${haproxyCfgOf emptyTunnelsCfg}
      haproxy -c -f ${haproxyCfgOf fullCfg}
      haproxy -c -f ${haproxyCfgOf ipv4OnlyCfg}
      haproxy -c -f ${haproxyCfgOf v4v6TunnelNamesCfg}

      map_path=$(grep -oE '/nix/store/[^)]+-tender-stack-relay-sni\.map' ${haproxyCfgOf fullCfg} | head -n 1)
      [ -n "$map_path" ]
      grep -qx 'esplora.example.test https-to-origin' "$map_path"
      grep -qx 'vss.example.test https-to-origin' "$map_path"
      [ "$(wc -l < "$map_path")" -eq 2 ]
      if grep -q 'Esplora' "$map_path"; then
        echo "SNI map retained uppercase hostname" >&2
        exit 1
      fi

      empty_map=$(grep -oE '/nix/store/[^)]+-tender-stack-relay-sni\.map' ${haproxyCfgOf emptyTunnelsCfg} | head -n 1)
      [ -n "$empty_map" ]
      [ ! -s "$empty_map" ]

      stub_ip="$TMPDIR/ip-stub"
      stub_nft="$TMPDIR/nft-stub"
      stub_wg="$TMPDIR/wg-stub"
      ip_log="$TMPDIR/ip.log"
      creds="$TMPDIR/creds"
      mkdir -p "$creds"

      good_key="$creds/wg-private-key"
      wg genkey > "$good_key"
      good_pub=$(wg pubkey < "$good_key")

      cat > "$stub_ip" <<'EOF'
      #!${pkgs.runtimeShell}
      if [ "''${1:-}" = "-j" ] && [ "''${2:-}" = "-d" ] && [ "''${3:-}" = "link" ] && [ "''${4:-}" = "show" ]; then
        if [ -n "''${STUB_IP_SHOW:-}" ]; then
          printf '%s\n' "$STUB_IP_SHOW"
          exit 0
        fi
        exit 1
      fi
      if [ "''${1:-}" = "-4" ] && [ "''${2:-}" = "-j" ] && [ "''${3:-}" = "route" ] && [ "''${4:-}" = "get" ]; then
        if [ -n "''${STUB_IP_ROUTE_GET_RC:-}" ]; then
          printf '%s\n' "''${STUB_IP_ROUTE_GET_ERR:-}" >&2
          exit "$STUB_IP_ROUTE_GET_RC"
        fi
        addr_key="STUB_IP_ROUTE_GET_''${5//./_}"
        val="''${!addr_key:-''${STUB_IP_ROUTE_GET:-}}"
        if [ -n "$val" ]; then
          printf '%s\n' "$val"
          exit 0
        fi
        echo "RTNETLINK answers: Network is unreachable" >&2
        exit 2
      fi
      if [ "''${1:-}" = "-4" ] && [ "''${2:-}" = "-j" ] && [ "''${3:-}" = "route" ] && [ "''${4:-}" = "show" ]; then
        if [ -n "''${STUB_IP_ROUTE_SHOW_RC:-}" ]; then
          printf '%s\n' "''${STUB_IP_ROUTE_SHOW_ERR:-}" >&2
          exit "$STUB_IP_ROUTE_SHOW_RC"
        fi
        if [ "''${5:-}" != "table" ] || [ "''${7:-}" != "match" ]; then
          echo "unexpected route show args: $*" >&2
          exit 99
        fi
        if [ -n "''${STUB_IP_ROUTE_SHOW_EXPECT_TABLE:-}" ] && [ "''${6:-}" != "$STUB_IP_ROUTE_SHOW_EXPECT_TABLE" ]; then
          echo "expected table $STUB_IP_ROUTE_SHOW_EXPECT_TABLE, got ''${6:-}" >&2
          exit 99
        fi
        if [ -n "''${STUB_IP_ROUTE_SHOW_EXPECT_ADDR:-}" ] && [ "''${8:-}" != "$STUB_IP_ROUTE_SHOW_EXPECT_ADDR" ]; then
          echo "expected match addr $STUB_IP_ROUTE_SHOW_EXPECT_ADDR, got ''${8:-}" >&2
          exit 99
        fi
        if [ -n "''${STUB_IP_ROUTE_SHOW:-}" ]; then
          printf '%s\n' "$STUB_IP_ROUTE_SHOW"
          exit 0
        fi
        printf '[]\n'
        exit 0
      fi
      if [ "''${STUB_IP_ADD_FAIL:-0}" = "1" ] && [ "''${1:-}" = "link" ] && [ "''${2:-}" = "add" ]; then
        echo "Error: Unknown device type." >&2
        exit 2
      fi
      if [ "''${STUB_IP_UP_FAIL:-0}" = "1" ] && [ "''${1:-}" = "link" ] && [ "''${2:-}" = "set" ] && [ "''${7:-}" = "up" ]; then
        echo "RTNETLINK answers: Address already in use" >&2
        exit 2
      fi
      if [ "''${STUB_IP_ROUTE_FAIL:-0}" = "1" ] && [ "''${1:-}" = "route" ] && [ "''${2:-}" = "add" ]; then
        echo "RTNETLINK answers: File exists" >&2
        exit 2
      fi
      printf '%s\n' "$*" >> "$STUB_IP_LOG"
      EOF
      chmod +x "$stub_ip"

      cat > "$stub_nft" <<'EOF'
      #!${pkgs.runtimeShell}
      if [ "''${STUB_NFT_FAIL:-0}" = "1" ]; then
        exit 1
      fi
      if [ -n "''${STUB_NFT_OUT:-}" ]; then
        printf '%s\n' "$STUB_NFT_OUT"
      else
        printf '%s\n' 'table inet tender-stack-relay { iifname "wg-relay" drop; oifname != "wg-relay" ip daddr { 10.100.0.2 } counter drop }'
      fi
      EOF
      chmod +x "$stub_nft"

      cat > "$stub_wg" <<'EOF'
      #!${pkgs.runtimeShell}
      if [ "''${1:-}" = "pubkey" ]; then
        if [ -n "''${STUB_WG_PUBKEY:-}" ]; then
          printf '%s\n' "$STUB_WG_PUBKEY"
          exit 0
        fi
        exec ${lib.getExe' pkgs.wireguard-tools "wg"} "$@"
      fi
      exit 0
      EOF
      chmod +x "$stub_wg"

      up_script="$TMPDIR/relay-up"
      down_script="$TMPDIR/relay-down"
      sed \
        -e "s|${lib.getExe' pkgs.iproute2 "ip"}|$stub_ip|g" \
        -e "s|${lib.getExe' pkgs.nftables "nft"}|$stub_nft|g" \
        -e "s|${lib.getExe' pkgs.wireguard-tools "wg"}|$stub_wg|g" \
        ${fullCfg.systemd.services.tender-stack-relay-wg.serviceConfig.ExecStart} > "$up_script"
      sed \
        -e "s|${lib.getExe' pkgs.iproute2 "ip"}|$stub_ip|g" \
        ${fullCfg.systemd.services.tender-stack-relay-wg.serviceConfig.ExecStopPost} > "$down_script"
      chmod +x "$up_script" "$down_script"

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_NFT_FAIL=1 CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly started without nftables table" >&2
        exit 1
      fi
      grep -q 'nftables isolation table inet tender-stack-relay for wg-relay is not loaded' err
      grep -q 'systemctl reload nftables.service, then systemctl restart tender-stack-relay-wg.service' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_NFT_OUT='table inet tender-stack-relay { iifname "wg-other" drop }' CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly started with mismatched nftables interface" >&2
        exit 1
      fi
      grep -q 'nftables isolation table inet tender-stack-relay for wg-relay is not loaded' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_NFT_OUT='table inet tender-stack-relay { iifname "wg-relay" drop; oifname != "wg-relay" ip daddr { 10.100.0.20 } counter drop }' CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly matched peer address prefix 10.100.0.20 for 10.100.0.2" >&2
        exit 1
      fi
      grep -q 'missing peer address 10.100.0.2' err
      grep -q 'systemctl reload nftables.service, then systemctl restart tender-stack-relay-wg.service' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_IP_ADD_FAIL=1 CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly succeeded on missing WireGuard kernel support" >&2
        exit 1
      fi
      grep -q 'failed to create WireGuard interface wg-relay (Error: Unknown device type.)' err
      grep -q 'CONFIG_WIREGUARD' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_IP_UP_FAIL=1 CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly succeeded on link-up EADDRINUSE" >&2
        exit 1
      fi
      grep -q 'Address already in use' err
      grep -q 'services.tender-stack.relay.tunnel.port' err
      grep -qx 'link del dev wg-relay' "$ip_log"

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_IP_ROUTE_FAIL=1 CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly succeeded on route EEXIST" >&2
        exit 1
      fi
      grep -q 'failed to add route 10.100.0.2/32 on wg-relay (RTNETLINK answers: File exists)' err
      grep -q 'inspect ip route show 10.100.0.2' err
      grep -q 'services.tender-stack.relay.tunnels.origin.address' err
      grep -q 'systemctl restart tender-stack-relay-wg.service' err
      grep -qx 'link del dev wg-relay' "$ip_log"

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" STUB_IP_SHOW='[{"linkinfo":{"info_kind":"wireguard"},"ifalias":"tender-stack-relay"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script"
      grep -qx 'link del dev wg-relay' "$ip_log"
      grep -qx 'link add dev wg-relay type wireguard' "$ip_log"
      grep -qx 'link set dev wg-relay alias tender-stack-relay' "$ip_log"
      grep -qx 'route add 10.100.0.2/32 dev wg-relay' "$ip_log"

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" STUB_IP_SHOW='[{"linkinfo":{"info_kind":"wireguard"},"ifalias":"tender-stack-relay"}]' \
        "$down_script"
      grep -qx 'link del dev wg-relay' "$ip_log"

      for bad_show in \
        '[{"linkinfo":{"info_kind":"wireguard"},"ifalias":"tender-stack-relay-client"}]' \
        '[{"linkinfo":{"info_kind":"wireguard"}}]' \
        '[{"linkinfo":{"info_kind":"dummy"},"ifalias":"tender-stack-relay"}]'; do
        : > "$ip_log"
        if STUB_IP_LOG="$ip_log" STUB_IP_SHOW="$bad_show" CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
          echo "relay-up unexpectedly accepted $bad_show" >&2
          exit 1
        fi
        grep -q 'refusing to replace pre-existing interface wg-relay' err
        grep -q 'then run systemctl restart tender-stack-relay-wg.service' err
        [ ! -s "$ip_log" ]

        : > "$ip_log"
        STUB_IP_LOG="$ip_log" STUB_IP_SHOW="$bad_show" "$down_script"
        [ ! -s "$ip_log" ]
      done

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_WG_PUBKEY="${pubA}" CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly accepted its own public key as peer" >&2
        exit 1
      fi
      grep -q "tunnel origin publicKey matches this relay's own WireGuard public key" err
      grep -q 'services.tender-stack.relay.tunnels.origin.publicKey' err
      grep -q 'tender-stack-relay-client-pubkey' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='[{"dst":"10.100.0.1","dev":"eth0","prefsrc":"10.100.0.50","flags":[]}]' \
        STUB_IP_ROUTE_GET_10_100_0_2='[{"dst":"10.100.0.2","dev":"eth0","prefsrc":"10.100.0.50","flags":[]}]' \
        STUB_IP_ROUTE_SHOW_EXPECT_TABLE='main' \
        STUB_IP_ROUTE_SHOW='[{"dst":"default","gateway":"192.0.2.1","dev":"eth0"},{"dst":"10.100.0.0/24","dev":"eth0","protocol":"kernel","scope":"link"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly created link on overlapping tunnel address subnet" >&2
        exit 1
      fi
      grep -q 'refusing to create wg-relay: tunnel address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on eth0\.' err
      grep -q 'services.tender-stack.relay.tunnel.address' err
      grep -q 'services.tender-stack.relay-client.serverAddress' err
      grep -q 'refusing to create wg-relay: tunnel origin peer address 10.100.0.2 overlaps existing on-link route 10.100.0.0/24 on eth0' err
      grep -q 'relay nftables output drop rules block off-tunnel traffic to 10.100.0.2 until rebuilt' err
      grep -q 'services.tender-stack.relay.tunnels.origin.address' err
      grep -q 'services.tender-stack.relay-client.address' err
      grep -q 'proxy.bindAddresses and proxyProtocol.bindAddresses if used' err
      grep -q 'rebuild the relay and every affected origin\.' err
      grep -q 'Note: removing a live LAN/VPC route can cut off this host; only if that route is stale' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='[{"dst":"10.100.0.1","dev":"eth0","prefsrc":"10.100.0.50"}]' \
        STUB_IP_ROUTE_SHOW_RC=2 \
        STUB_IP_ROUTE_SHOW_ERR='RTNETLINK answers: Operation not permitted' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly allowed failed route show classification" >&2
        exit 1
      fi
      grep -q 'failed to classify route for 10.100.0.1 in table main on eth0 (exit 2: RTNETLINK answers: Operation not permitted)' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='[{"dst":"10.100.0.1","dev":"eth0","prefsrc":"10.100.0.50"}]' \
        STUB_IP_ROUTE_SHOW='[]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly allowed unknown gateway-less match" >&2
        exit 1
      fi
      grep -q 'refusing to create wg-relay: tunnel address 10.100.0.1 overlaps an existing on-link route on eth0\.' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='[{"dst":"10.100.0.1","gateway":"10.100.0.1","dev":"eth0"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly allowed on-link gateway matching tunnel address" >&2
        exit 1
      fi
      grep -q 'refusing to create wg-relay: tunnel address 10.100.0.1 matches gateway 10.100.0.1 on eth0\.' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='[{"type":"local","dst":"10.100.0.1","dev":"lo","table":"local"}]' \
        STUB_IP_ROUTE_SHOW_EXPECT_TABLE='local' \
        STUB_IP_ROUTE_SHOW_EXPECT_ADDR='10.100.0.1' \
        STUB_IP_ROUTE_SHOW='[{"type":"local","dst":"10.100.0.1","dev":"eth0","protocol":"kernel","scope":"host"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly created link on local address collision" >&2
        exit 1
      fi
      grep -q 'refusing to create wg-relay: tunnel address 10.100.0.1 is already assigned locally on eth0\.' err
      grep -q 'Inspect: ip -4 addr show to 10.100.0.1' err
      grep -q 'Note: removing a live LAN/VPC address can cut off this host; only if that address is stale' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='[{"type":"broadcast","dst":"10.100.0.1","dev":"eth0","table":"local"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly created link on broadcast route collision" >&2
        exit 1
      fi
      grep -q 'refusing to create wg-relay: tunnel address 10.100.0.1 collides with broadcast route on eth0\.' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_10_100_0_1='not-json' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly succeeded on unparseable route get output" >&2
        exit 1
      fi
      grep -q 'failed to parse ip route get output for 10.100.0.1' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_RC=1 \
        STUB_IP_ROUTE_GET_ERR='Object "route" is unknown' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly failed open on non-exit-2 ip failure" >&2
        exit 1
      fi
      grep -q 'ip route get 10.100.0.1 failed (exit 1: Object "route" is unknown)' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET_RC=2 \
        STUB_IP_ROUTE_GET_ERR='RTNETLINK answers: Operation not permitted' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script" 2> err; then
        echo "relay-up unexpectedly failed open on unexpected RTNETLINK error" >&2
        exit 1
      fi
      grep -q 'ip route get 10.100.0.1 failed (exit 2: RTNETLINK answers: Operation not permitted)' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","gateway":"192.0.2.1","dev":"eth0"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script"
      grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","via":{"family":"inet6","host":"fe80::1"},"dev":"eth0"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script"
      grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","dev":"ppp0","table":"51820"}]' \
        STUB_IP_ROUTE_SHOW_EXPECT_TABLE='51820' \
        STUB_IP_ROUTE_SHOW='[{"dst":"default","dev":"ppp0","scope":"link"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script"
      grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" \
        STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","dev":"tun0"}]' \
        STUB_IP_ROUTE_SHOW_EXPECT_TABLE='main' \
        STUB_IP_ROUTE_SHOW='[{"dst":"0.0.0.0/1","dev":"tun0","scope":"link"}]' \
        CREDENTIALS_DIRECTORY="$creds" "$up_script"
      grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

      stub_root_id="$TMPDIR/id-root"
      cat > "$stub_root_id" <<'EOF'
      #!${pkgs.runtimeShell}
      echo 0
      EOF
      chmod +x "$stub_root_id"

      gen_pkg=${
        lib.findFirst (
          p: (p.name or "") == "tender-stack-relay-pubkey"
        ) (throw "missing relay pubkey") fullCfg.environment.systemPackages
      }
      man_pkg=${
        lib.findFirst (
          p: (p.name or "") == "tender-stack-relay-pubkey"
        ) (throw "missing manual relay pubkey") manualKeyCfg.environment.systemPackages
      }

      gen_pub_bin="$TMPDIR/gen-pub"
      man_pub_bin="$TMPDIR/man-pub"
      missing_key="$TMPDIR/missing.key"
      bad_key="$TMPDIR/bad.key"
      printf 'not-a-key\n' > "$bad_key"

      sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
          -e "s|/var/lib/tender-stack-relay/wireguard.key|$missing_key|g" \
          "$gen_pkg/bin/tender-stack-relay-pubkey" > "$gen_pub_bin"
      chmod +x "$gen_pub_bin"
      if "$gen_pub_bin" 2> err; then exit 1; fi
      grep -q 'restore .* from backup or leave it absent to generate a new WireGuard identity .* then run systemctl restart tender-stack-relay-key.service tender-stack-relay-wg.service' err
      grep -q 'update serverPublicKey' err

      sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
          -e "s|/var/lib/tender-stack-relay/wireguard.key|$bad_key|g" \
          "$gen_pkg/bin/tender-stack-relay-pubkey" > "$gen_pub_bin"
      if "$gen_pub_bin" 2> err; then exit 1; fi
      grep -q "private key at $bad_key is not a valid WireGuard key; restore .* from backup or move it aside .* then run systemctl restart tender-stack-relay-key.service tender-stack-relay-wg.service" err

      state_dir="$TMPDIR/relay-state"
      mkdir -p "$state_dir"
      printf 'not-a-key\n' > "$state_dir/wireguard.key"
      STATE_DIRECTORY="$state_dir" ${fullCfg.systemd.services.tender-stack-relay-key.serviceConfig.ExecStart}
      grep -qx 'not-a-key' "$state_dir/wireguard.key"
      mv "$state_dir/wireguard.key" "$state_dir/wireguard.key.corrupt"
      STATE_DIRECTORY="$state_dir" ${fullCfg.systemd.services.tender-stack-relay-key.serviceConfig.ExecStart}
      sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
          -e "s|/var/lib/tender-stack-relay/wireguard.key|$state_dir/wireguard.key|g" \
          "$gen_pkg/bin/tender-stack-relay-pubkey" > "$gen_pub_bin"
      recovered_pub=$("$gen_pub_bin")
      [ "$recovered_pub" = "$(wg pubkey < "$state_dir/wireguard.key")" ]

      sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
          -e "s|/var/lib/tender-stack-relay/wireguard.key|$good_key|g" \
          "$gen_pkg/bin/tender-stack-relay-pubkey" > "$gen_pub_bin"
      [ "$("$gen_pub_bin")" = "$good_pub" ]

      sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
          -e "s|/run/secrets/relay-wg.key|$missing_key|g" \
          "$man_pkg/bin/tender-stack-relay-pubkey" > "$man_pub_bin"
      chmod +x "$man_pub_bin"
      if "$man_pub_bin" 2> err; then exit 1; fi
      grep -q 'check services.tender-stack.relay.tunnel.privateKeyFile' err
      grep -q 'systemctl restart tender-stack-relay-wg.service' err
      if grep -q 'tender-stack-relay-key.service' err; then
        echo "operator-supplied pubkey helper named nonexistent keygen service" >&2
        exit 1
      fi

      sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
          -e "s|/run/secrets/relay-wg.key|$bad_key|g" \
          "$man_pkg/bin/tender-stack-relay-pubkey" > "$man_pub_bin"
      if "$man_pub_bin" 2> err; then exit 1; fi
      grep -q "is not a valid WireGuard key; check services.tender-stack.relay.tunnel.privateKeyFile" err

      touch $out
    ''
