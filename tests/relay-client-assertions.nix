# Spec: specs/architecture.md: relay-client module assertions, endpoint/key validation, nftables ruleset validation, networkd coexistence, and handshake check behaviour, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  pubA = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";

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
        a: !a.assertion && lib.hasPrefix "services.tender-stack.relay-client" a.message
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

  ipEndpointSettings = {
    services.tender-stack.relay-client = {
      enable = true;
      endpoint = "198.51.100.1:51820";
      serverPublicKey = pubA;
      serverAddress = "10.100.0.1";
      address = "10.100.0.2";
      allowedTCPPorts = [
        443
        39735
        443
      ];
    };
  };

  dnsEndpointSettings = lib.recursiveUpdate ipEndpointSettings {
    services.tender-stack.relay-client.endpoint = "relay.example.test:51820";
  };

  ipCfg = eval ipEndpointSettings;
  dnsCfg = eval dnsEndpointSettings;
  dnsNoRefreshCfg = eval (
    lib.recursiveUpdate dnsEndpointSettings {
      services.tender-stack.relay-client.endpointRefreshSeconds = 0;
    }
  );
  networkdCfg = eval (
    lib.recursiveUpdate ipEndpointSettings {
      networking.useNetworkd = true;
    }
  );
  manualKeyCfg = eval (
    lib.recursiveUpdate ipEndpointSettings {
      services.tender-stack.relay-client.privateKeyFile = "/run/secrets/relay-client-wg.key";
    }
  );
  closedPortsCfg = eval {
    services.tender-stack.relay-client = {
      enable = true;
      endpoint = "[2001:db8::1]:51820";
      serverPublicKey = pubA;
    };
  };
  zeroGraceCfg = eval (
    lib.recursiveUpdate ipEndpointSettings {
      services.tender-stack.relay-client.healthCheck.graceSeconds = 0;
    }
  );

  extractChain =
    tableContent: chainName:
    let
      parts = lib.splitString "chain ${chainName} {" tableContent;
    in
    if builtins.length parts < 2 then
      ""
    else
      builtins.head (lib.splitString "\n}" (builtins.elemAt parts 1));

  ipTable = ipCfg.networking.nftables.tables.tender-stack-relay-client.content;
  ipInputChain = extractChain ipTable "input";
  ipForwardChain = extractChain ipTable "forward";

  checkScript = ipCfg.systemd.services.tender-stack-relay-client-check.serviceConfig.ExecStart;

  wrong = lib.runTests {
    testOffByDefault = {
      expr =
        let
          cfg = eval { };
        in
        {
          enabled = cfg.services.tender-stack.relay-client.enable;
          hasTable = cfg.networking.nftables.tables ? tender-stack-relay-client;
          hasWgUnit = cfg.systemd.services ? tender-stack-relay-client-wg;
          hasKeyUnit = cfg.systemd.services ? tender-stack-relay-client-key;
          hasCheckUnit = cfg.systemd.services ? tender-stack-relay-client-check;
          hasCheckTimer = cfg.systemd.timers ? tender-stack-relay-client-check;
          hasEndpointUnit = cfg.systemd.services ? tender-stack-relay-client-endpoint;
          hasNetwork = cfg.systemd.network.networks ? "10-tender-stack-relay-client";
          hasPubkey = lib.any (
            p: lib.getName p == "tender-stack-relay-client-pubkey"
          ) cfg.environment.systemPackages;
        };
      expected = {
        enabled = false;
        hasTable = false;
        hasWgUnit = false;
        hasKeyUnit = false;
        hasCheckUnit = false;
        hasCheckTimer = false;
        hasEndpointUnit = false;
        hasNetwork = false;
        hasPubkey = false;
      };
    };

    testIpEndpointWiring = {
      expr = {
        failed = failing ipEndpointSettings;
        inherit (ipCfg) warnings;
        closedWarnings = closedPortsCfg.warnings;
        nftables = ipCfg.networking.nftables.enable;
        dhcpcdDeny = ipCfg.networking.dhcpcd.denyInterfaces;
        inputEstablished = lib.hasInfix ''iifname "wg-relay" ct state established,related accept'' ipInputChain;
        inputPortRule = lib.hasInfix ''iifname "wg-relay" ip saddr 10.100.0.1 ip daddr 10.100.0.2 tcp dport { 443, 39735 } accept'' ipInputChain;
        inputDrop = lib.hasInfix ''iifname "wg-relay" drop'' ipInputChain;
        forwardDropIn = lib.hasInfix ''iifname "wg-relay" drop'' ipForwardChain;
        forwardDropOut = lib.hasInfix ''oifname "wg-relay" drop'' ipForwardChain;
        hasKeyUnit = ipCfg.systemd.services ? tender-stack-relay-client-key;
        wgRequiresNftables = lib.elem "nftables.service" ipCfg.systemd.services.tender-stack-relay-client-wg.requires;
        wgAfterNetworkOnline = lib.elem "network-online.target" ipCfg.systemd.services.tender-stack-relay-client-wg.after;
        wgWantsNetworkOnline = lib.elem "network-online.target" ipCfg.systemd.services.tender-stack-relay-client-wg.wants;
        wgAfterScriptedAddrs =
          let
            scriptedCfg = eval (
              lib.recursiveUpdate ipEndpointSettings {
                networking.interfaces.eth0.ipv4.addresses = [
                  {
                    address = "192.0.2.2";
                    prefixLength = 24;
                  }
                ];
              }
            );
          in
          lib.elem "network-addresses-eth0.service" scriptedCfg.systemd.services.tender-stack-relay-client-wg.after;
        wgNoScriptedAddrsUnderNetworkd =
          !(lib.any (lib.hasPrefix "network-addresses-") networkdCfg.systemd.services.tender-stack-relay-client-wg.after);
        wgRuntimeDir = ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.RuntimeDirectory;
        wgRuntimeMode =
          ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.RuntimeDirectoryMode;
        wgCredential = ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.LoadCredential;
        wgCaps = ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.CapabilityBoundingSet;
        wgFamilies =
          ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.RestrictAddressFamilies;
        wgDynamic = ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.DynamicUser;
        checkRequisite = ipCfg.systemd.services.tender-stack-relay-client-check.requisite;
        checkCaps =
          ipCfg.systemd.services.tender-stack-relay-client-check.serviceConfig.CapabilityBoundingSet;
        checkFamilies =
          ipCfg.systemd.services.tender-stack-relay-client-check.serviceConfig.RestrictAddressFamilies;
        checkDynamic = ipCfg.systemd.services.tender-stack-relay-client-check.serviceConfig.DynamicUser;
        checkCalendar = ipCfg.systemd.timers.tender-stack-relay-client-check.timerConfig.OnCalendar;
        hasEndpointUnit = ipCfg.systemd.services ? tender-stack-relay-client-endpoint;
        hasNetworkdWhenOff = ipCfg.systemd.network.networks ? "10-tender-stack-relay-client";
        hasNetworkdUnmanaged =
          networkdCfg.systemd.network.networks."10-tender-stack-relay-client".linkConfig.Unmanaged;
        hasNetworkdName =
          networkdCfg.systemd.network.networks."10-tender-stack-relay-client".matchConfig.Name;
        manualNoKeyUnit = manualKeyCfg.systemd.services ? tender-stack-relay-client-key;
        manualCredential =
          manualKeyCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.LoadCredential;
      };
      expected = {
        failed = [ ];
        warnings = [ ];
        closedWarnings = [
          "services.tender-stack.relay-client.allowedTCPPorts is empty; all inbound connections from the relay over wg-relay will be dropped until allowedTCPPorts lists the origin service ports (such as 443 or P2P ports)."
        ];
        nftables = true;
        dhcpcdDeny = [ "wg-relay" ];
        inputEstablished = true;
        inputPortRule = true;
        inputDrop = true;
        forwardDropIn = true;
        forwardDropOut = true;
        hasKeyUnit = true;
        wgRequiresNftables = true;
        wgAfterNetworkOnline = true;
        wgWantsNetworkOnline = true;
        wgAfterScriptedAddrs = true;
        wgNoScriptedAddrsUnderNetworkd = true;
        wgRuntimeDir = "tender-stack-relay-client-wg";
        wgRuntimeMode = "0755";
        wgCredential = "wg-private-key:/var/lib/tender-stack-relay-client/wireguard.key";
        wgCaps = [ "CAP_NET_ADMIN" ];
        wgFamilies = [ "AF_NETLINK" ];
        wgDynamic = true;
        checkRequisite = [ "tender-stack-relay-client-wg.service" ];
        checkCaps = [ "CAP_NET_ADMIN" ];
        checkFamilies = [ "AF_NETLINK" ];
        checkDynamic = true;
        checkCalendar = "*:0/1";
        hasEndpointUnit = false;
        hasNetworkdWhenOff = false;
        hasNetworkdUnmanaged = true;
        hasNetworkdName = "wg-relay";
        manualNoKeyUnit = false;
        manualCredential = "wg-private-key:/run/secrets/relay-client-wg.key";
      };
    };

    testDnsEndpointAndClosedPorts = {
      expr = {
        dnsFailed = failing dnsEndpointSettings;
        dnsHasEndpoint = dnsCfg.systemd.services ? tender-stack-relay-client-endpoint;
        dnsEndpointType = dnsCfg.systemd.services.tender-stack-relay-client-endpoint.serviceConfig.Type;
        dnsEndpointRestart =
          dnsCfg.systemd.services.tender-stack-relay-client-endpoint.serviceConfig.Restart;
        dnsEndpointStartLimit =
          dnsCfg.systemd.services.tender-stack-relay-client-endpoint.unitConfig.StartLimitIntervalSec;
        dnsEndpointBindsTo = dnsCfg.systemd.services.tender-stack-relay-client-endpoint.bindsTo;
        dnsNoRefreshHasEndpoint = dnsNoRefreshCfg.systemd.services ? tender-stack-relay-client-endpoint;
        dnsNoRefreshRestart =
          dnsNoRefreshCfg.systemd.services.tender-stack-relay-client-endpoint.serviceConfig.Restart;
        closedFailed = failing {
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "[2001:db8::1]:51820";
            serverPublicKey = pubA;
          };
        };
        closedNoTcpAccept = lib.hasInfix "tcp dport {" closedPortsCfg.networking.nftables.tables.tender-stack-relay-client.content;
      };
      expected = {
        dnsFailed = [ ];
        dnsHasEndpoint = true;
        dnsEndpointType = "simple";
        dnsEndpointRestart = "always";
        dnsEndpointStartLimit = 0;
        dnsEndpointBindsTo = [ "tender-stack-relay-client-wg.service" ];
        dnsNoRefreshHasEndpoint = true;
        dnsNoRefreshRestart = "on-failure";
        closedFailed = [ ];
        closedNoTcpAccept = false;
      };
    };

    testAssertions = {
      expr = {
        existingInterface = failing {
          networking.interfaces.wg0.useDHCP = false;
          services.tender-stack.relay-client = {
            enable = true;
            interface = "wg0";
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
          };
        };
        existingWireguard = failing {
          networking.wireguard.interfaces.wg0.privateKeyFile = "/run/secrets/wg0.key";
          services.tender-stack.relay-client = {
            enable = true;
            interface = "wg0";
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
          };
        };
        existingWgQuick = failing {
          networking.wg-quick.interfaces.wg0.privateKeyFile = "/run/secrets/wg0.key";
          services.tender-stack.relay-client = {
            enable = true;
            interface = "wg0";
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
          };
        };
        existingNetdev = failing {
          systemd.network.netdevs."20-wg0".netdevConfig = {
            Kind = "wireguard";
            Name = "wg0";
          };
          services.tender-stack.relay-client = {
            enable = true;
            interface = "wg0";
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
          };
        };
        sameAddress = failing {
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
            serverAddress = "10.100.0.1";
            address = "10.100.0.1";
          };
        };
        endpointRoutingLoop = failing {
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "10.100.0.1:51820";
            serverPublicKey = pubA;
            serverAddress = "10.100.0.1";
            address = "10.100.0.2";
          };
        };
        noNftables = failing {
          networking.nftables.enable = false;
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
          };
        };
        keepaliveBoundaryFails = failing {
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
            persistentKeepalive = 25;
            healthCheck.maxHandshakeAge = 205;
          };
        };
        keepaliveBoundaryPasses = failing {
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
            persistentKeepalive = 25;
            healthCheck.maxHandshakeAge = 206;
          };
        };
        highKeepaliveFailsDefault = failing {
          services.tender-stack.relay-client = {
            enable = true;
            endpoint = "198.51.100.1:51820";
            serverPublicKey = pubA;
            persistentKeepalive = 120;
          };
        };
      };
      expected = {
        existingInterface = [
          "services.tender-stack.relay-client.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        existingWireguard = [
          "services.tender-stack.relay-client.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        existingWgQuick = [
          "services.tender-stack.relay-client.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        existingNetdev = [
          "services.tender-stack.relay-client.interface (wg0) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name."
        ];
        sameAddress = [
          "services.tender-stack.relay-client.address (10.100.0.1) must differ from serverAddress (10.100.0.1): assign a distinct tunnel IPv4 address."
        ];
        endpointRoutingLoop = [
          "services.tender-stack.relay-client.endpoint host (10.100.0.1) cannot match inner tunnel serverAddress (10.100.0.1) or address (10.100.0.2): use the relay's public IP or hostname to avoid routing the tunnel into itself."
        ];
        noNftables = [
          "services.tender-stack.relay-client requires networking.nftables.enable = true for mandatory VPS-to-origin isolation: enable networking.nftables."
        ];
        keepaliveBoundaryFails = [
          "services.tender-stack.relay-client.healthCheck.maxHandshakeAge (205) must exceed 180 + persistentKeepalive (205): raise healthCheck.maxHandshakeAge or lower persistentKeepalive."
        ];
        keepaliveBoundaryPasses = [ ];
        highKeepaliveFailsDefault = [
          "services.tender-stack.relay-client.healthCheck.maxHandshakeAge (300) must exceed 180 + persistentKeepalive (300): raise healthCheck.maxHandshakeAge or lower persistentKeepalive."
        ];
      };
    };

    testTypeValidation = {
      expr = {
        interfaceEth0 = admits [ "services" "tender-stack" "relay-client" "interface" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.interface = "eth0";
          }
        );
        interfaceLo = admits [ "services" "tender-stack" "relay-client" "interface" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.interface = "lo";
          }
        );
        endpointWildcardV4 = admits [ "services" "tender-stack" "relay-client" "endpoint" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.endpoint = "0.0.0.0:51820";
          }
        );
        endpointWildcardV6 = admits [ "services" "tender-stack" "relay-client" "endpoint" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.endpoint = "[::]:51820";
          }
        );
        endpointOnion = admits [ "services" "tender-stack" "relay-client" "endpoint" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.endpoint = "${lib.fixedWidthString 56 "a" ""}.onion:51820";
          }
        );
        endpointNoPort = admits [ "services" "tender-stack" "relay-client" "endpoint" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.endpoint = "198.51.100.1";
          }
        );
        keyInStore = admits [ "services" "tender-stack" "relay-client" "privateKeyFile" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.privateKeyFile = "${pkgs.writeText "wg-key" "secret"}";
          }
        );
        keyWithPercent = admits [ "services" "tender-stack" "relay-client" "privateKeyFile" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.privateKeyFile = "/run/secrets/%n.key";
          }
        );
        mtuTooLow = admits [ "services" "tender-stack" "relay-client" "mtu" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.mtu = 1279;
          }
        );
        mtuTooHigh = admits [ "services" "tender-stack" "relay-client" "mtu" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.mtu = 1421;
          }
        );
        badPubkey = admits [ "services" "tender-stack" "relay-client" "serverPublicKey" ] (
          lib.recursiveUpdate ipEndpointSettings {
            services.tender-stack.relay-client.serverPublicKey = "bogus";
          }
        );
      };
      expected = {
        interfaceEth0 = false;
        interfaceLo = false;
        endpointWildcardV4 = false;
        endpointWildcardV6 = false;
        endpointOnion = false;
        endpointNoPort = false;
        keyInStore = false;
        keyWithPercent = false;
        mtuTooLow = false;
        mtuTooHigh = false;
        badPubkey = false;
      };
    };
  };
in
if wrong != [ ] then
  throw "relay-client assertions: ${lib.generators.toPretty { } wrong}"
else
  pkgs.runCommand "relay-client-assertions" { nativeBuildInputs = [ pkgs.wireguard-tools ]; } ''
    set -euo pipefail
    printf '%s\n' ${lib.escapeShellArgs ipCfg.systemd.services.nftables.serviceConfig.ExecStart} > /dev/null
    printf '%s\n' ${lib.escapeShellArgs closedPortsCfg.systemd.services.nftables.serviceConfig.ExecStart} > /dev/null

    stub_wg="$TMPDIR/wg-stub"
    stamp="$TMPDIR/created_at"
    script="$TMPDIR/check"
    zero_grace_script="$TMPDIR/check-zero-grace"

    sed \
      -e "s|${lib.getExe' pkgs.wireguard-tools "wg"}|$stub_wg|g" \
      -e "s|/run/tender-stack-relay-client-wg/created_at|$stamp|g" \
      ${checkScript} > "$script"
    sed \
      -e "s|${lib.getExe' pkgs.wireguard-tools "wg"}|$stub_wg|g" \
      -e "s|/run/tender-stack-relay-client-wg/created_at|$stamp|g" \
      ${zeroGraceCfg.systemd.services.tender-stack-relay-client-check.serviceConfig.ExecStart} > "$zero_grace_script"
    chmod +x "$script" "$zero_grace_script"

    now=$(date +%s)

    cat > "$stub_wg" <<'EOF'
    #!${pkgs.runtimeShell}
    printf 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=\t%s\n' "$(date +%s)"
    EOF
    chmod +x "$stub_wg"
    if "$script" 2> err; then exit 1; fi
    grep -q 'relay peer not configured on wg-relay; run systemctl restart tender-stack-relay-client-wg.service' err

    cat > "$stub_wg" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '${pubA}\t0\n'
    EOF
    echo "$((now - 10))" > "$stamp"
    "$script" > out
    grep -q 'awaiting initial handshake within grace' out

    if "$zero_grace_script" 2> err; then exit 1; fi
    grep -q 'no WireGuard handshake completed' err

    echo "corrupted-stamp" > "$stamp"
    if "$script" 2> err; then exit 1; fi
    grep -q 'no WireGuard handshake completed' err

    echo "$((now - 120))" > "$stamp"
    if "$script" 2> err; then exit 1; fi
    grep -q 'no WireGuard handshake completed' err
    grep -q 'tender-stack-relay-pubkey' err

    rm -f "$stamp"
    if "$script" 2> err; then exit 1; fi
    grep -q 'no WireGuard handshake completed' err

    cat > "$stub_wg" <<EOF
    #!${pkgs.runtimeShell}
    printf '${pubA}\t%s\n' "$((now - 305))"
    EOF
    if "$script" 2> err; then exit 1; fi
    grep -q 'latest handshake is .* old (max 300s)' err
    grep -q 'tender-stack-relay-pubkey' err
    grep -q 'systemctl restart tender-stack-relay-client-wg.service' err

    cat > "$stub_wg" <<EOF
    #!${pkgs.runtimeShell}
    printf '${pubA}\t%s\n' "$((now + 120))"
    EOF
    if "$script" 2> err; then exit 1; fi
    grep -q 'latest handshake timestamp is 1[12][0-9]s in the future; check system clock synchronization (timedatectl)' err

    cat > "$stub_wg" <<EOF
    #!${pkgs.runtimeShell}
    printf '${pubA}\t%s\n' "$((now - 10))"
    EOF
    "$script"

    cat > "$stub_wg" <<'EOF'
    #!${pkgs.runtimeShell}
    exit 1
    EOF
    if "$script" 2> err; then exit 1; fi
    grep -q 'failed to query WireGuard interface wg-relay; run systemctl restart tender-stack-relay-client-wg.service' err

    cat > "$stub_wg" <<'EOF'
    #!${pkgs.runtimeShell}
    printf '${pubA}\tnot-a-number\n'
    EOF
    if "$script" 2> err; then exit 1; fi
    grep -q "unexpected handshake timestamp 'not-a-number' on wg-relay" err

    stub_ip="$TMPDIR/ip-stub"
    stub_nft="$TMPDIR/nft-stub"
    stub_wg_up="$TMPDIR/wg-up-stub"
    ip_log="$TMPDIR/ip.log"
    creds="$TMPDIR/creds"
    rdir="$TMPDIR/runtime"
    mkdir -p "$creds" "$rdir"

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
      printf '%s\n' 'table inet tender-stack-relay-client { iifname "wg-relay" drop }'
    fi
    EOF
    chmod +x "$stub_nft"

    cat > "$stub_wg_up" <<'EOF'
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
    chmod +x "$stub_wg_up"

    up_script="$TMPDIR/client-up"
    down_script="$TMPDIR/client-down"
    sed \
      -e "s|${lib.getExe' pkgs.iproute2 "ip"}|$stub_ip|g" \
      -e "s|${lib.getExe' pkgs.nftables "nft"}|$stub_nft|g" \
      -e "s|${lib.getExe' pkgs.wireguard-tools "wg"}|$stub_wg_up|g" \
      ${ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.ExecStart} > "$up_script"
    sed \
      -e "s|${lib.getExe' pkgs.iproute2 "ip"}|$stub_ip|g" \
      ${ipCfg.systemd.services.tender-stack-relay-client-wg.serviceConfig.ExecStopPost} > "$down_script"
    chmod +x "$up_script" "$down_script"

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" STUB_NFT_FAIL=1 CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly started without nftables table" >&2
      exit 1
    fi
    grep -q 'nftables isolation table inet tender-stack-relay-client for wg-relay is not loaded' err
    grep -q 'systemctl reload nftables.service, then systemctl restart tender-stack-relay-client-wg.service' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" STUB_NFT_OUT='table inet tender-stack-relay-client { iifname "wg-other" drop }' CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly started with mismatched nftables interface" >&2
      exit 1
    fi
    grep -q 'nftables isolation table inet tender-stack-relay-client for wg-relay is not loaded' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" STUB_IP_ADD_FAIL=1 CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly succeeded on missing WireGuard kernel support" >&2
      exit 1
    fi
    grep -q 'failed to create WireGuard interface wg-relay (Error: Unknown device type.)' err
    grep -q 'CONFIG_WIREGUARD' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" STUB_IP_ROUTE_FAIL=1 CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly succeeded on route EEXIST" >&2
      exit 1
    fi
    grep -q 'failed to add route 10.100.0.1/32 on wg-relay (RTNETLINK answers: File exists)' err
    grep -q 'inspect ip route show 10.100.0.1' err
    grep -q 'services.tender-stack.relay-client.serverAddress' err
    grep -q 'systemctl restart tender-stack-relay-client-wg.service' err
    grep -qx 'link del dev wg-relay' "$ip_log"

    : > "$ip_log"
    STUB_IP_LOG="$ip_log" STUB_IP_SHOW='[{"linkinfo":{"info_kind":"wireguard"},"ifalias":"tender-stack-relay-client"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script"
    grep -qx 'link del dev wg-relay' "$ip_log"
    grep -qx 'link add dev wg-relay type wireguard' "$ip_log"
    grep -qx 'link set dev wg-relay alias tender-stack-relay-client' "$ip_log"
    grep -qx 'route add 10.100.0.1/32 dev wg-relay' "$ip_log"
    grep -qE '^[0-9]+$' "$rdir/created_at"

    : > "$ip_log"
    STUB_IP_LOG="$ip_log" STUB_IP_SHOW='[{"linkinfo":{"info_kind":"wireguard"},"ifalias":"tender-stack-relay-client"}]' \
      "$down_script"
    grep -qx 'link del dev wg-relay' "$ip_log"

    for bad_show in \
      '[{"linkinfo":{"info_kind":"wireguard"},"ifalias":"tender-stack-relay"}]' \
      '[{"linkinfo":{"info_kind":"wireguard"}}]' \
      '[{"linkinfo":{"info_kind":"dummy"},"ifalias":"tender-stack-relay-client"}]'; do
      : > "$ip_log"
      if STUB_IP_LOG="$ip_log" STUB_IP_SHOW="$bad_show" CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
        echo "client-up unexpectedly accepted $bad_show" >&2
        exit 1
      fi
      grep -q 'refusing to replace pre-existing interface wg-relay' err
      grep -q 'then run systemctl restart tender-stack-relay-client-wg.service' err
      [ ! -s "$ip_log" ]

      : > "$ip_log"
      STUB_IP_LOG="$ip_log" STUB_IP_SHOW="$bad_show" "$down_script"
      [ ! -s "$ip_log" ]
    done

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" STUB_WG_PUBKEY="${pubA}" CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly accepted its own public key as serverPublicKey" >&2
      exit 1
    fi
    grep -q "serverPublicKey matches this origin's own WireGuard public key" err
    grep -q 'services.tender-stack.relay-client.serverPublicKey' err
    grep -q 'tender-stack-relay-pubkey' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET_10_100_0_2='[{"dst":"10.100.0.2","dev":"eth0","prefsrc":"10.100.0.50"}]' \
      STUB_IP_ROUTE_GET_10_100_0_1='[{"dst":"10.100.0.1","dev":"eth0","prefsrc":"10.100.0.50"}]' \
      STUB_IP_ROUTE_SHOW_EXPECT_TABLE='main' \
      STUB_IP_ROUTE_SHOW='[{"dst":"default","gateway":"192.0.2.1","dev":"eth0"},{"dst":"10.100.0.0/24","dev":"eth0","protocol":"kernel","scope":"link"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly created link on overlapping tunnel address subnet" >&2
      exit 1
    fi
    grep -q 'refusing to create wg-relay: tunnel address 10.100.0.2 overlaps existing on-link route 10.100.0.0/24 on eth0\.' err
    grep -q 'services.tender-stack.relay-client.address' err
    grep -q 'services.tender-stack.relay.tunnels.<name>.address' err
    grep -q 'proxy.bindAddresses and proxyProtocol.bindAddresses if used' err
    grep -q 'refusing to create wg-relay: peer address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on eth0\.' err
    grep -q "services.tender-stack.relay-client.serverAddress, the relay's services.tender-stack.relay.tunnel.address, and serverAddress on every other origin of that relay" err
    grep -q 'rebuild the relay and every affected origin\.' err
    grep -q 'Note: removing a live LAN/VPC route can cut off this host; only if that route is stale' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET_10_100_0_2='[{"dst":"10.100.0.2","gateway":"192.0.2.1","dev":"eth0"}]' \
      STUB_IP_ROUTE_GET_10_100_0_1='[{"dst":"10.100.0.1","gateway":"10.100.0.1","dev":"eth0"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly allowed on-link gateway matching serverAddress" >&2
      exit 1
    fi
    grep -q 'refusing to create wg-relay: peer address 10.100.0.1 matches gateway 10.100.0.1 on eth0\.' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET_10_100_0_2='[{"type":"local","dst":"10.100.0.2","dev":"lo","table":"local"}]' \
      STUB_IP_ROUTE_SHOW_EXPECT_TABLE='local' \
      STUB_IP_ROUTE_SHOW_EXPECT_ADDR='10.100.0.2' \
      STUB_IP_ROUTE_SHOW='[{"type":"local","dst":"10.100.0.2","dev":"eth0","protocol":"kernel","scope":"host"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly created link on local address collision" >&2
      exit 1
    fi
    grep -q 'refusing to create wg-relay: tunnel address 10.100.0.2 is already assigned locally on eth0\.' err
    grep -q 'Inspect: ip -4 addr show to 10.100.0.2' err
    grep -q 'Note: removing a live LAN/VPC address can cut off this host; only if that address is stale' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    if STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET_RC=127 \
      STUB_IP_ROUTE_GET_ERR='command not found' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script" 2> err; then
      echo "client-up unexpectedly failed open on ip exit 127" >&2
      exit 1
    fi
    grep -q 'ip route get 10.100.0.2 failed (exit 127: command not found)' err
    [ ! -s "$ip_log" ]

    : > "$ip_log"
    STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","gateway":"192.0.2.1","dev":"eth0"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script"
    grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

    : > "$ip_log"
    STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","dev":"ppp0","table":"51820"}]' \
      STUB_IP_ROUTE_SHOW_EXPECT_TABLE='51820' \
      STUB_IP_ROUTE_SHOW='[{"dst":"default","dev":"ppp0","scope":"link"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script"
    grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

    : > "$ip_log"
    STUB_IP_LOG="$ip_log" \
      STUB_IP_ROUTE_GET='[{"dst":"10.100.0.1","dev":"tun0"}]' \
      STUB_IP_ROUTE_SHOW_EXPECT_TABLE='main' \
      STUB_IP_ROUTE_SHOW='[{"dst":"0.0.0.0/1","dev":"tun0","scope":"link"}]' \
      CREDENTIALS_DIRECTORY="$creds" RUNTIME_DIRECTORY="$rdir" "$up_script"
    grep -qx 'link add dev wg-relay type wireguard' "$ip_log"

    stub_root_id="$TMPDIR/id-root"
    cat > "$stub_root_id" <<'EOF'
    #!${pkgs.runtimeShell}
    echo 0
    EOF
    chmod +x "$stub_root_id"

    gen_pkg=${
      lib.findFirst (
        p: (p.name or "") == "tender-stack-relay-client-pubkey"
      ) (throw "missing client pubkey") ipCfg.environment.systemPackages
    }
    man_pkg=${
      lib.findFirst (
        p: (p.name or "") == "tender-stack-relay-client-pubkey"
      ) (throw "missing manual client pubkey") manualKeyCfg.environment.systemPackages
    }

    gen_pub_bin="$TMPDIR/gen-pub"
    man_pub_bin="$TMPDIR/man-pub"
    missing_key="$TMPDIR/missing.key"
    bad_key="$TMPDIR/bad.key"
    printf 'not-a-key\n' > "$bad_key"

    sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
        -e "s|/var/lib/tender-stack-relay-client/wireguard.key|$missing_key|g" \
        "$gen_pkg/bin/tender-stack-relay-client-pubkey" > "$gen_pub_bin"
    chmod +x "$gen_pub_bin"
    if "$gen_pub_bin" 2> err; then exit 1; fi
    grep -q 'restore .* from backup or leave it absent to generate a new WireGuard identity .* then run systemctl restart tender-stack-relay-client-key.service tender-stack-relay-client-wg.service' err
    grep -q 'update tunnels.<name>.publicKey' err

    sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
        -e "s|/var/lib/tender-stack-relay-client/wireguard.key|$bad_key|g" \
        "$gen_pkg/bin/tender-stack-relay-client-pubkey" > "$gen_pub_bin"
    if "$gen_pub_bin" 2> err; then exit 1; fi
    grep -q "private key at $bad_key is not a valid WireGuard key; restore .* from backup or move it aside .* then run systemctl restart tender-stack-relay-client-key.service tender-stack-relay-client-wg.service" err

    state_dir="$TMPDIR/client-state"
    mkdir -p "$state_dir"
    printf 'not-a-key\n' > "$state_dir/wireguard.key"
    STATE_DIRECTORY="$state_dir" ${ipCfg.systemd.services.tender-stack-relay-client-key.serviceConfig.ExecStart}
    grep -qx 'not-a-key' "$state_dir/wireguard.key"
    mv "$state_dir/wireguard.key" "$state_dir/wireguard.key.corrupt"
    STATE_DIRECTORY="$state_dir" ${ipCfg.systemd.services.tender-stack-relay-client-key.serviceConfig.ExecStart}
    sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
        -e "s|/var/lib/tender-stack-relay-client/wireguard.key|$state_dir/wireguard.key|g" \
        "$gen_pkg/bin/tender-stack-relay-client-pubkey" > "$gen_pub_bin"
    recovered_pub=$("$gen_pub_bin")
    [ "$recovered_pub" = "$(wg pubkey < "$state_dir/wireguard.key")" ]

    sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
        -e "s|/var/lib/tender-stack-relay-client/wireguard.key|$good_key|g" \
        "$gen_pkg/bin/tender-stack-relay-client-pubkey" > "$gen_pub_bin"
    [ "$("$gen_pub_bin")" = "$good_pub" ]

    sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
        -e "s|/run/secrets/relay-client-wg.key|$missing_key|g" \
        "$man_pkg/bin/tender-stack-relay-client-pubkey" > "$man_pub_bin"
    chmod +x "$man_pub_bin"
    if "$man_pub_bin" 2> err; then exit 1; fi
    grep -q 'check services.tender-stack.relay-client.privateKeyFile' err
    grep -q 'systemctl restart tender-stack-relay-client-wg.service' err
    if grep -q 'tender-stack-relay-client-key.service' err; then
      echo "operator-supplied pubkey helper named nonexistent keygen service" >&2
      exit 1
    fi

    sed -e "s|${lib.getExe' pkgs.coreutils "id"}|$stub_root_id|g" \
        -e "s|/run/secrets/relay-client-wg.key|$bad_key|g" \
        "$man_pkg/bin/tender-stack-relay-client-pubkey" > "$man_pub_bin"
    if "$man_pub_bin" 2> err; then exit 1; fi
    grep -q "is not a valid WireGuard key; check services.tender-stack.relay-client.privateKeyFile" err

    touch "$out"
  ''
