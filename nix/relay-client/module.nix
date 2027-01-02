# Spec: specs/architecture.md: origin-side WireGuard client connecting outbound to a VPS ingress relay with bidirectional nftables isolation and handshake-age health check.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    attrValues
    concatMapStringsSep
    elem
    escapeShellArg
    getExe'
    hasSuffix
    match
    mkDefault
    mkEnableOption
    mkIf
    mkOption
    optional
    optionalAttrs
    optionalString
    toLower
    types
    unique
    ;

  cfg = config.services.tender-stack.relay-client;
  address = import ../address.nix lib;
  hardening = import ../hardening.nix;
  wg = import ../wireguard.nix { inherit lib pkgs; };

  stateDirName = "tender-stack-relay-client";
  runtimeDirName = "tender-stack-relay-client-wg";
  linkAlias = "tender-stack-relay-client";
  createdAtFile = "/run/${runtimeDirName}/created_at";
  autoKey = cfg.privateKeyFile == null;
  keyFile = if autoKey then "/var/lib/${stateDirName}/wireguard.key" else toString cfg.privateKeyFile;

  extractEndpointHost =
    s:
    let
      v6 = match "^\\[([0-9a-fA-F:]+)]:([1-9][0-9]{0,4})$" s;
      plain = match "^([^:]+):([1-9][0-9]{0,4})$" s;
    in
    if v6 != null then
      builtins.elemAt v6 0
    else if plain != null then
      builtins.elemAt plain 0
    else
      null;

  isValidEndpoint =
    s:
    let
      host = extractEndpointHost s;
    in
    address.isSocketAddress s
    && host != null
    && !(hasSuffix ".onion" (toLower host))
    && !(address.isWildcard host);

  isDnsEndpoint =
    s:
    let
      host = extractEndpointHost s;
    in
    host != null && address.isDnsHostname host;

  endpointType = types.addCheck types.str isValidEndpoint // {
    description = "WireGuard UDP endpoint (ipv4:port, [ipv6]:port, or hostname:port; non-wildcard, non-.onion)";
  };

  allowedPorts = unique cfg.allowedTCPPorts;
  endpointHost = extractEndpointHost cfg.endpoint;
  dnsEndpoint = isDnsEndpoint cfg.endpoint;

  netdevNames = map (nd: nd.netdevConfig.Name or "") (
    attrValues (config.systemd.network.netdevs or { })
  );
  interfaceCollidesDeclared =
    ((config.networking.interfaces or { }) ? ${cfg.interface})
    || ((config.networking.wireguard.interfaces or { }) ? ${cfg.interface})
    || ((config.networking.wg-quick.interfaces or { }) ? ${cfg.interface})
    || elem cfg.interface netdevNames;

  formatPrefixOverlaps = concatMapStringsSep ", " (o: "${o.prefix} on ${o.interface}");
  prefixOverlapsFor =
    target:
    wg.declaredIPv4PrefixOverlaps {
      interfaces = config.networking.interfaces or { };
      excludeInterface = cfg.interface;
      inherit target;
    };
  addressPrefixOverlaps = prefixOverlapsFor cfg.address;
  serverAddressPrefixOverlaps = prefixOverlapsFor cfg.serverAddress;

  missingKeyRemedy =
    if autoKey then
      "restore ${toString keyFile} from backup or leave it absent to generate a new WireGuard identity (update tunnels.<name>.publicKey on the relay from tender-stack-relay-client-pubkey), then run systemctl restart tender-stack-relay-client-key.service tender-stack-relay-client-wg.service"
    else
      "check services.tender-stack.relay-client.privateKeyFile (${toString cfg.privateKeyFile}) and run systemctl restart tender-stack-relay-client-wg.service";

  malformedKeyRemedy =
    if autoKey then
      "restore ${toString keyFile} from backup or move it aside (moving aside generates a new WireGuard identity; update tunnels.<name>.publicKey on the relay from tender-stack-relay-client-pubkey), then run systemctl restart tender-stack-relay-client-key.service tender-stack-relay-client-wg.service"
    else
      "check services.tender-stack.relay-client.privateKeyFile (${toString cfg.privateKeyFile}) and run systemctl restart tender-stack-relay-client-wg.service";

  wgSetupScript = pkgs.writeShellScript "tender-stack-relay-client-wg-up" ''
    set -euo pipefail
    ip_bin=${escapeShellArg (getExe' pkgs.iproute2 "ip")}
    nft_bin=${escapeShellArg (getExe' pkgs.nftables "nft")}
    wg_bin=${escapeShellArg (getExe' pkgs.wireguard-tools "wg")}
    jq_bin=${escapeShellArg (getExe' pkgs.jq "jq")}
    iface=${escapeShellArg cfg.interface}
    alias_tag=${escapeShellArg linkAlias}
    key="$CREDENTIALS_DIRECTORY/wg-private-key"
    malformed_remedy=${escapeShellArg malformedKeyRemedy}

    if ! self_pubkey=$("$wg_bin" pubkey < "$key" 2>/dev/null) || [ -z "$self_pubkey" ]; then
      echo "tender-stack-relay-client-wg: private key at ${toString keyFile} is not a valid WireGuard key; $malformed_remedy" >&2
      exit 1
    fi
    if [ "$self_pubkey" = ${escapeShellArg cfg.serverPublicKey} ]; then
      echo "tender-stack-relay-client-wg: serverPublicKey matches this origin's own WireGuard public key; set services.tender-stack.relay-client.serverPublicKey to the relay's key from tender-stack-relay-pubkey" >&2
      exit 1
    fi

    # nftables.service uses RemainAfterExit+reloadIfChanged (specs/upstream-evidence.md), so verify our table is loaded.
    if ! table_out=$("$nft_bin" list table inet tender-stack-relay-client 2>/dev/null) || [[ $table_out != *"\"$iface\""* ]]; then
      echo "tender-stack-relay-client-wg: nftables isolation table inet tender-stack-relay-client for $iface is not loaded; inspect journalctl -u nftables.service and run systemctl reload nftables.service, then systemctl restart tender-stack-relay-client-wg.service" >&2
      exit 1
    fi

    if details=$("$ip_bin" -j -d link show dev "$iface" 2>/dev/null); then
      kind=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].linkinfo.info_kind // ""' 2>/dev/null || true)
      alias=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].ifalias // ""' 2>/dev/null || true)
      if [ "$kind" = "wireguard" ] && [ "$alias" = "$alias_tag" ]; then
        "$ip_bin" link del dev "$iface"
      else
        echo "tender-stack-relay-client-wg: refusing to replace pre-existing interface $iface not created by this unit (note: origin nftables drop rules are active on $iface); choose a dedicated WireGuard name in services.tender-stack.relay-client.interface, or check wg show $iface first, remove a stale link with ip link del dev $iface, then run systemctl restart tender-stack-relay-client-wg.service" >&2
        exit 1
      fi
    fi

    created=0
    cleanup() {
      if [ "$created" -eq 1 ]; then
        "$ip_bin" link del dev "$iface" 2>/dev/null || true
      fi
    }
    trap cleanup EXIT

    # Linux ignores IFLA_IFALIAS on RTM_NEWLINK (specs/upstream-evidence.md); set alias right after add.
    if ! err_out=$("$ip_bin" link add dev "$iface" type wireguard 2>&1); then
      echo "tender-stack-relay-client-wg: failed to create WireGuard interface $iface ($err_out); ensure the kernel supports WireGuard (CONFIG_WIREGUARD, unavailable in some container kernels)" >&2
      exit 1
    fi
    created=1
    "$ip_bin" link set dev "$iface" alias "$alias_tag"
    "$wg_bin" set "$iface" private-key "$key"
    "$ip_bin" address replace ${escapeShellArg "${cfg.address}/32"} dev "$iface"
    "$ip_bin" link set dev "$iface" mtu ${toString cfg.mtu} up
    if ! err_out=$("$ip_bin" route add ${escapeShellArg "${cfg.serverAddress}/32"} dev "$iface" 2>&1); then
      echo "tender-stack-relay-client-wg: failed to add route ${cfg.serverAddress}/32 on $iface ($err_out); inspect ip route show ${cfg.serverAddress}, then assign a distinct IPv4 address in services.tender-stack.relay-client.serverAddress and the relay's services.tender-stack.relay.tunnel.address (or remove the conflicting route and run systemctl restart tender-stack-relay-client-wg.service)" >&2
      exit 1
    fi
    ${
      if dnsEndpoint then
        ''
          "$wg_bin" set "$iface" \
            peer ${escapeShellArg cfg.serverPublicKey} \
            allowed-ips ${escapeShellArg "${cfg.serverAddress}/32"} \
            persistent-keepalive ${toString cfg.persistentKeepalive}
        ''
      else
        ''
          "$wg_bin" set "$iface" \
            peer ${escapeShellArg cfg.serverPublicKey} \
            allowed-ips ${escapeShellArg "${cfg.serverAddress}/32"} \
            endpoint ${escapeShellArg cfg.endpoint} \
            persistent-keepalive ${toString cfg.persistentKeepalive}
        ''
    }
    ${escapeShellArg (getExe' pkgs.coreutils "date")} +%s > "$RUNTIME_DIRECTORY/created_at.new"
    ${escapeShellArg (getExe' pkgs.coreutils "chmod")} 0644 "$RUNTIME_DIRECTORY/created_at.new"
    ${escapeShellArg (getExe' pkgs.coreutils "mv")} -fT "$RUNTIME_DIRECTORY/created_at.new" "$RUNTIME_DIRECTORY/created_at"
    created=0
  '';

  wgTeardownScript = pkgs.writeShellScript "tender-stack-relay-client-wg-down" ''
    set -euo pipefail
    ip_bin=${escapeShellArg (getExe' pkgs.iproute2 "ip")}
    jq_bin=${escapeShellArg (getExe' pkgs.jq "jq")}
    iface=${escapeShellArg cfg.interface}
    alias_tag=${escapeShellArg linkAlias}
    if details=$("$ip_bin" -j -d link show dev "$iface" 2>/dev/null); then
      kind=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].linkinfo.info_kind // ""' 2>/dev/null || true)
      alias=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].ifalias // ""' 2>/dev/null || true)
      if [ "$kind" = "wireguard" ] && [ "$alias" = "$alias_tag" ]; then
        "$ip_bin" link del dev "$iface" 2>/dev/null || true
      fi
    fi
  '';

  endpointScript = pkgs.writeShellScript "tender-stack-relay-client-endpoint" (
    if cfg.endpointRefreshSeconds > 0 then
      ''
        set -euo pipefail
        while true; do
          WG_ENDPOINT_RESOLUTION_RETRIES=5 ${escapeShellArg (getExe' pkgs.wireguard-tools "wg")} set \
            ${escapeShellArg cfg.interface} \
            peer ${escapeShellArg cfg.serverPublicKey} \
            endpoint ${escapeShellArg cfg.endpoint}
          ${escapeShellArg (getExe' pkgs.coreutils "sleep")} ${toString cfg.endpointRefreshSeconds}
        done
      ''
    else
      ''
        set -euo pipefail
        exec env WG_ENDPOINT_RESOLUTION_RETRIES=5 ${escapeShellArg (getExe' pkgs.wireguard-tools "wg")} set \
          ${escapeShellArg cfg.interface} \
          peer ${escapeShellArg cfg.serverPublicKey} \
          endpoint ${escapeShellArg cfg.endpoint}
      ''
  );

  handshakeCheckScript = pkgs.writeShellScript "tender-stack-relay-client-check" ''
    set -euo pipefail
    iface=${escapeShellArg cfg.interface}
    expected_peer=${escapeShellArg cfg.serverPublicKey}
    max_age=${toString cfg.healthCheck.maxHandshakeAge}
    grace=${toString cfg.healthCheck.graceSeconds}
    stamp_file=${escapeShellArg createdAtFile}

    if ! output=$(${escapeShellArg (getExe' pkgs.wireguard-tools "wg")} show "$iface" latest-handshakes); then
      echo "tender-stack-relay-client-check: failed to query WireGuard interface $iface; run systemctl restart tender-stack-relay-client-wg.service" >&2
      exit 1
    fi

    latest=""
    while IFS=$'\t' read -r peer ts; do
      if [ "$peer" = "$expected_peer" ]; then
        latest="$ts"
        break
      fi
    done <<< "$output"

    if [ -z "$latest" ]; then
      echo "tender-stack-relay-client-check: relay peer not configured on $iface; run systemctl restart tender-stack-relay-client-wg.service" >&2
      exit 1
    fi

    if ! [[ $latest =~ ^[0-9]+$ ]]; then
      echo "tender-stack-relay-client-check: unexpected handshake timestamp '$latest' on $iface; inspect wg show $iface latest-handshakes and run systemctl restart tender-stack-relay-client-wg.service" >&2
      exit 1
    fi

    now=$(${escapeShellArg (getExe' pkgs.coreutils "date")} +%s)

    if [ "$latest" -eq 0 ]; then
      if [ "$grace" -gt 0 ] && [ -r "$stamp_file" ]; then
        created=$(< "$stamp_file")
        if [[ $created =~ ^[0-9]+$ ]]; then
          up_age=$((now - created))
          if [ "$up_age" -ge 0 ] && [ "$up_age" -lt "$grace" ]; then
            echo "tender-stack-relay-client-check: $iface: awaiting initial handshake within grace (''${up_age}s < ''${grace}s)"
            exit 0
          fi
        fi
      fi
      echo "tender-stack-relay-client-check: $iface: no WireGuard handshake completed; verify relay endpoint (check journalctl -u tender-stack-relay-client-endpoint.service for DNS endpoints), match tender-stack-relay-pubkey to serverPublicKey and tender-stack-relay-client-pubkey to relay tunnels.<name>.publicKey, and check services.tender-stack.relay.firewall.interfaces plus provider and outbound UDP firewalls" >&2
      exit 1
    fi

    age=$((now - latest))
    if [ "$age" -lt -60 ]; then
      ahead=$((-age))
      echo "tender-stack-relay-client-check: $iface: latest handshake timestamp is ''${ahead}s in the future; check system clock synchronization (timedatectl)" >&2
      exit 1
    fi
    if [ "$age" -gt "$max_age" ]; then
      echo "tender-stack-relay-client-check: $iface: latest handshake is ''${age}s old (max ''${max_age}s); verify relay endpoint (check journalctl -u tender-stack-relay-client-endpoint.service for DNS endpoints), match tender-stack-relay-pubkey to serverPublicKey and tender-stack-relay-client-pubkey to relay tunnels.<name>.publicKey, check outbound UDP connectivity, and run systemctl restart tender-stack-relay-client-wg.service to reconnect immediately" >&2
      exit 1
    fi
  '';
in
{
  imports = [ ../backups.nix ];

  options.services.tender-stack.relay-client = {
    enable = mkEnableOption "origin-side WireGuard client connecting outbound to a VPS ingress relay. Enables `networking.nftables` by default (incompatible with iptables `networking.firewall.extraCommands` and may require intervention alongside Docker)";

    interface = mkOption {
      type = wg.wgInterfaceType;
      default = "wg-relay";
      description = "Dedicated WireGuard interface name starting with `wg` (must not collide with another declared interface; note that the origin nftables drop rules also apply by interface name even if an undeclared existing `wg*` link causes setup to refuse takeover).";
    };

    endpoint = mkOption {
      type = endpointType;
      example = "198.51.100.1:51820";
      description = "Relay WireGuard UDP endpoint (`ipv4:port`, `[ipv6]:port`, or `hostname:port`). Must not match the inner tunnel `serverAddress` or `address`.";
    };

    serverPublicKey = mkOption {
      type = wg.wgPublicKeyType;
      description = "Relay's WireGuard base64 public key (printed on the relay by `tender-stack-relay-pubkey`).";
    };

    serverAddress = mkOption {
      type = wg.ipv4UnicastType;
      default = "10.100.0.1";
      description = "Relay's WireGuard tunnel IPv4 address (outside your LAN subnet).";
    };

    address = mkOption {
      type = wg.ipv4UnicastType;
      default = "10.100.0.2";
      description = "Origin's WireGuard tunnel IPv4 address (must differ from `serverAddress` and stay outside your LAN subnet).";
    };

    allowedTCPPorts = mkOption {
      type = types.listOf types.port;
      default = [ ];
      example = [
        443
        39735
      ];
      description = "TCP ports on this origin admitted from `serverAddress` over `interface`. Individual services must still open `firewall.interfaces` for `interface`.";
    };

    mtu = mkOption {
      type = types.ints.between 1280 1420;
      default = 1280;
      description = "WireGuard interface MTU in bytes (1280 to 1420).";
    };

    persistentKeepalive = mkOption {
      type = types.ints.between 1 65535;
      default = 25;
      description = "WireGuard `PersistentKeepalive` interval in seconds to maintain outbound NAT/CGNAT mappings.";
    };

    endpointRefreshSeconds = mkOption {
      type = types.ints.unsigned;
      default = 300;
      description = "Interval in seconds for re-resolving a DNS `endpoint` in `tender-stack-relay-client-endpoint.service` (0 resolves once with failure retries; unused for literal IP endpoints).";
    };

    privateKeyFile = mkOption {
      type = types.nullOr wg.secretFileType;
      default = null;
      example = "/run/secrets/relay-client-wg.key";
      description = "Absolute path outside `/nix/store` (without `%`) to a pre-provisioned WireGuard private key. When null, a `0600` key is generated atomically in `/var/lib/tender-stack-relay-client/wireguard.key`. Changing this key changes the origin's public key (printed by `tender-stack-relay-client-pubkey`) and requires updating `tunnels.<name>.publicKey` on the relay.";
    };

    healthCheck = {
      maxHandshakeAge = mkOption {
        type = types.ints.positive;
        default = 300;
        description = "Maximum age in seconds of the latest WireGuard handshake before `tender-stack-relay-client-check.service` fails (must exceed `180 + persistentKeepalive`, WireGuard's `REJECT_AFTER_TIME` plus keepalive window).";
      };

      graceSeconds = mkOption {
        type = types.ints.unsigned;
        default = 90;
        description = "Initial grace window in seconds after `tender-stack-relay-client-wg.service` creates the interface before failing on a missing initial handshake (0 disables grace).";
      };
    };
  };

  config = mkIf cfg.enable {
    boot.kernelModules = [ "wireguard" ];

    services.tender-stack.internal.stateDirectories =
      optional autoKey "/var/lib/${stateDirName}" ++ optional autoKey "/var/lib/private/${stateDirName}";

    networking = {
      dhcpcd.denyInterfaces = [ cfg.interface ];

      nftables = {
        enable = mkDefault true;
        tables.tender-stack-relay-client = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority filter - 10; policy accept;
              iifname "${cfg.interface}" ct state established,related accept
              ${optionalString (allowedPorts != [ ]) ''
                iifname "${cfg.interface}" ip saddr ${cfg.serverAddress} ip daddr ${cfg.address} tcp dport { ${
                  concatMapStringsSep ", " toString allowedPorts
                } } accept
              ''}
              iifname "${cfg.interface}" drop
            }

            chain forward {
              type filter hook forward priority filter - 10; policy accept;
              iifname "${cfg.interface}" drop
              oifname "${cfg.interface}" drop
            }
          '';
        };
      };
    };

    systemd = {
      network.networks."10-tender-stack-relay-client" =
        mkIf (config.networking.useNetworkd || config.systemd.network.enable)
          {
            matchConfig.Name = cfg.interface;
            linkConfig.Unmanaged = true;
          };

      services = {
        tender-stack-relay-client-wg = {
          description = "WireGuard tunnel interface for tender-stack relay client (${cfg.interface})";
          after = [
            "network-pre.target"
            "nftables.service"
          ]
          ++ optional autoKey "tender-stack-relay-client-key.service";
          requires = [
            "nftables.service"
          ]
          ++ optional autoKey "tender-stack-relay-client-key.service";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = hardening // {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = wgSetupScript;
            ExecStopPost = wgTeardownScript;
            DynamicUser = true;
            RuntimeDirectory = runtimeDirName;
            RuntimeDirectoryMode = "0755";
            LoadCredential = "wg-private-key:${keyFile}";
            CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
            AmbientCapabilities = [ "CAP_NET_ADMIN" ];
            RestrictAddressFamilies = [ "AF_NETLINK" ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        };

        tender-stack-relay-client-check = {
          description = "Check that tender-stack relay client WireGuard handshake is recent";
          requisite = [ "tender-stack-relay-client-wg.service" ];
          after = [ "tender-stack-relay-client-wg.service" ];
          serviceConfig = hardening // {
            Type = "oneshot";
            ExecStart = handshakeCheckScript;
            DynamicUser = true;
            # wg show queries Generic Netlink in the host network namespace (GENL_UNS_ADMIN_PERM).
            CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
            AmbientCapabilities = [ "CAP_NET_ADMIN" ];
            RestrictAddressFamilies = [ "AF_NETLINK" ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        };
      }
      // optionalAttrs autoKey {
        tender-stack-relay-client-key = wg.mkKeygenService {
          inherit stateDirName;
          wgUnit = "tender-stack-relay-client-wg";
          description = "Generate WireGuard private key for tender-stack relay client";
        };
      }
      // optionalAttrs dnsEndpoint {
        tender-stack-relay-client-endpoint = {
          description = "Resolve DNS endpoint for tender-stack relay client (${cfg.interface})";
          bindsTo = [ "tender-stack-relay-client-wg.service" ];
          after = [
            "tender-stack-relay-client-wg.service"
            "network-online.target"
          ];
          wants = [ "network-online.target" ];
          wantedBy = [ "tender-stack-relay-client-wg.service" ];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening // {
            Type = "simple";
            ExecStart = endpointScript;
            Restart = if cfg.endpointRefreshSeconds > 0 then "always" else "on-failure";
            RestartSec = 30;
            DynamicUser = true;
            CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
            AmbientCapabilities = [ "CAP_NET_ADMIN" ];
            RestrictAddressFamilies = [
              "AF_NETLINK"
              "AF_INET"
              "AF_INET6"
              "AF_UNIX"
            ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        };
      };

      timers.tender-stack-relay-client-check = {
        description = "Periodic WireGuard handshake-age check for tender-stack relay client";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:0/1";
          Unit = "tender-stack-relay-client-check.service";
        };
      };
    };

    environment.systemPackages = [
      pkgs.wireguard-tools
      (wg.mkPubkeyWrapper {
        name = "tender-stack-relay-client-pubkey";
        inherit keyFile;
        missingRemedy = missingKeyRemedy;
        malformedRemedy = malformedKeyRemedy;
      })
    ];

    warnings =
      optional (allowedPorts == [ ])
        "services.tender-stack.relay-client.allowedTCPPorts is empty; all inbound connections from the relay over ${cfg.interface} will be dropped until allowedTCPPorts lists the origin service ports (such as 443 or P2P ports).";

    assertions = [
      {
        assertion = !interfaceCollidesDeclared;
        message = "services.tender-stack.relay-client.interface (${cfg.interface}) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name.";
      }
      {
        assertion = cfg.address != cfg.serverAddress;
        message = "services.tender-stack.relay-client.address (${cfg.address}) must differ from serverAddress (${cfg.serverAddress}): assign a distinct tunnel IPv4 address.";
      }
      {
        assertion = addressPrefixOverlaps == [ ];
        message = "services.tender-stack.relay-client.address (${cfg.address}) falls inside declared interface prefix(es) ${formatPrefixOverlaps addressPrefixOverlaps}: set a non-overlapping IPv4 address in services.tender-stack.relay-client.address and the relay's services.tender-stack.relay.tunnels.<name>.address (plus services.tender-stack.proxy.bindAddresses and proxyProtocol.bindAddresses if used), or change the conflicting networking.interfaces.*.ipv4.addresses entry (changing a live LAN or VPC address can cut off remote access).";
      }
      {
        assertion = serverAddressPrefixOverlaps == [ ];
        message = "services.tender-stack.relay-client.serverAddress (${cfg.serverAddress}) falls inside declared interface prefix(es) ${formatPrefixOverlaps serverAddressPrefixOverlaps}: set a non-overlapping IPv4 address in services.tender-stack.relay-client.serverAddress, the relay's services.tender-stack.relay.tunnel.address, and serverAddress on every other origin of that relay (plus services.tender-stack.proxy.proxyProtocol.trustedProxies if used), or change the conflicting networking.interfaces.*.ipv4.addresses entry (changing a live LAN or VPC address can cut off remote access).";
      }
      {
        assertion = endpointHost != cfg.serverAddress && endpointHost != cfg.address;
        message = "services.tender-stack.relay-client.endpoint host (${toString endpointHost}) cannot match inner tunnel serverAddress (${cfg.serverAddress}) or address (${cfg.address}): use the relay's public IP or hostname to avoid routing the tunnel into itself.";
      }
      {
        assertion = config.networking.nftables.enable;
        message = "services.tender-stack.relay-client requires networking.nftables.enable = true for mandatory VPS-to-origin isolation: enable networking.nftables.";
      }
      {
        assertion = cfg.healthCheck.maxHandshakeAge > 180 + cfg.persistentKeepalive;
        message = "services.tender-stack.relay-client.healthCheck.maxHandshakeAge (${toString cfg.healthCheck.maxHandshakeAge}) must exceed 180 + persistentKeepalive (${
          toString (180 + cfg.persistentKeepalive)
        }): raise healthCheck.maxHandshakeAge or lower persistentKeepalive.";
      }
    ];
  };
}
