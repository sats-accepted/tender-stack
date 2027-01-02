# Spec: specs/architecture.md: VPS ingress relay (WireGuard tunnel + HAProxy L4 SNI passthrough with PROXY protocol v2 and raw TCP forwarding).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    attrNames
    attrValues
    concatLists
    concatMap
    concatMapStringsSep
    concatStringsSep
    elem
    escapeShellArg
    filter
    foldl'
    genAttrs
    getExe'
    length
    mapAttrsToList
    mkDefault
    mkEnableOption
    mkForce
    mkIf
    mkOption
    optional
    optionalAttrs
    optionalString
    replaceStrings
    toLower
    types
    unique
    ;

  cfg = config.services.tender-stack.relay;
  address = import ../address.nix lib;
  hardening = import ../hardening.nix;
  wg = import ../wireguard.nix { inherit lib pkgs; };

  stateDirName = "tender-stack-relay";
  linkAlias = "tender-stack-relay";
  autoKey = cfg.tunnel.privateKeyFile == null;
  keyFile =
    if autoKey then "/var/lib/${stateDirName}/wireguard.key" else toString cfg.tunnel.privateKeyFile;

  tcpForwardSubmodule = types.submodule {
    options = {
      listenPort = mkOption {
        type = types.port;
        example = 9735;
        description = "Public TCP port HAProxy listens on for raw TCP forwarding (must not collide with 443, SSH ports, or another forward).";
      };

      targetPort = mkOption {
        type = types.port;
        example = 9735;
        description = "Target TCP port on the tunnel peer (forwarded without PROXY protocol, e.g. BOLT #8 Lightning P2P).";
      };

      enableIPv6 = mkOption {
        type = types.bool;
        default = false;
        description = "Also listen on `[::]:<listenPort>` (`v6only`) with layered `/64`, `/48`, and aggregate IPv6 connection caps. Off by default to protect LDK's 250 unchanneled peer limit against single-allocation `/56` IPv6 floods.";
      };

      maxConns = mkOption {
        type = types.ints.positive;
        default = 250;
        description = "Maximum total concurrent IPv4 connections accepted on this forward, including peers with open channels. Default 250 fits a homelab or small LSP; raise when serving more than 250 simultaneous peers.";
      };

      maxConnsPerIp = mkOption {
        type = types.ints.positive;
        default = 4;
        description = "Maximum concurrent connections per IPv4 `/32` (and per IPv6 `/64` when `enableIPv6` is true). Multiple clients behind one carrier CGNAT IPv4 address share this cap; raise if needed for dense NAT.";
      };

      maxConnsPerIPv6Prefix48 = mkOption {
        type = types.ints.positive;
        default = 8;
        description = "Maximum concurrent connections per IPv6 `/48` prefix when `enableIPv6` is true.";
      };

      ipv6MaxConns = mkOption {
        type = types.ints.positive;
        default = 64;
        description = "Aggregate concurrent connection cap on the IPv6 frontend when `enableIPv6` is true, keeping IPv6 from saturating IPv4 peers.";
      };

      connRatePer10s = mkOption {
        type = types.ints.positive;
        default = 10;
        description = "Maximum new connections per 10 s per IPv4 `/32` (and per IPv6 `/64` when `enableIPv6` is true).";
      };
    };
  };

  tunnelSubmodule = types.submodule {
    options = {
      publicKey = mkOption {
        type = wg.wgPublicKeyType;
        description = "Origin peer's WireGuard base64 public key (printed on the origin by `tender-stack-relay-client-pubkey`).";
      };

      address = mkOption {
        type = wg.ipv4UnicastType;
        example = "10.100.0.2";
        description = "Origin peer's WireGuard tunnel IPv4 address (distinct from `tunnel.address` and every other tunnel, outside any local LAN subnet; must equal that origin's `services.tender-stack.relay-client.address`).";
      };

      sniNames = mkOption {
        type = types.listOf address.dnsHostnameType;
        default = [ ];
        example = [
          "esplora.example.test"
          "vss.example.test"
          "rgs.example.test"
        ];
        description = "DNS hostnames matched case-insensitively on TLS ClientHello SNI and forwarded on port 443 with PROXY protocol v2 (requires `services.tender-stack.proxy.proxyProtocol` on the origin trusting this relay's `tunnel.address`). Publish RFC 8657 CAA records (`validationmethods=dns-01`, then pinned to the origin's `accounturi`) before pointing DNS `A`/`AAAA` records at the relay.";
      };

      httpsTargetPort = mkOption {
        type = types.port;
        default = 443;
        description = "Target TCP port on the origin peer for SNI-matched HTTPS connections.";
      };

      tcpForwards = mkOption {
        type = types.listOf tcpForwardSubmodule;
        default = [ ];
        description = "Raw TCP forwards (without PROXY protocol) routed down this tunnel, for protocols such as BOLT #8 Lightning P2P.";
      };
    };
  };

  tunnelList = mapAttrsToList (name: t: t // { inherit name; }) cfg.tunnels;
  invalidTunnelNames = filter (n: builtins.match "^[a-z0-9][a-z0-9-]{0,31}$" n == null) (
    attrNames cfg.tunnels
  );

  tunnelAddresses = map (t: t.address) tunnelList;
  relayAddressColliders = map (t: t.name) (filter (t: t.address == cfg.tunnel.address) tunnelList);

  duplicateAddressDetails = concatMap (
    a:
    let
      owners = map (t: t.name) (filter (t: t.address == a) tunnelList);
    in
    optional (length owners > 1) "${a} (${concatStringsSep ", " owners})"
  ) (unique tunnelAddresses);

  tunnelPubkeys = map (t: t.publicKey) tunnelList;
  duplicatePubkeyDetails = concatMap (
    k:
    let
      owners = map (t: t.name) (filter (t: t.publicKey == k) tunnelList);
    in
    optional (length owners > 1) "${k} (${concatStringsSep ", " owners})"
  ) (unique tunnelPubkeys);

  emptyTunnels = map (t: t.name) (filter (t: t.sniNames == [ ] && t.tcpForwards == [ ]) tunnelList);

  sniEntries = concatMap (
    t:
    map (host: {
      host = toLower host;
      backend = "https-to-${t.name}";
      tunnelName = t.name;
    }) t.sniNames
  ) tunnelList;

  sniHosts = map (e: e.host) sniEntries;
  duplicateSniHosts = filter (h: length (filter (x: x == h) sniHosts) > 1) (unique sniHosts);

  allTcpForwards = concatMap (
    t:
    map (
      f:
      f
      // {
        tunnelName = t.name;
        tunnelAddress = t.address;
      }
    ) t.tcpForwards
  ) tunnelList;

  tcpListenPorts = map (f: f.listenPort) allTcpForwards;
  publicTcpPorts = [ 443 ] ++ unique tcpListenPorts;
  tcpPort443Tunnels = unique (map (f: f.tunnelName) (filter (f: f.listenPort == 443) allTcpForwards));
  duplicateTcpPorts = filter (p: length (filter (x: x == p) tcpListenPorts) > 1) (
    unique tcpListenPorts
  );

  sshPorts =
    if config.services.openssh.enable or false then
      unique (
        (config.services.openssh.ports or [ ])
        ++ concatMap (a: optional ((a.port or null) != null) a.port) (
          config.services.openssh.listenAddresses or [ ]
        )
      )
    else
      [ ];
  sshPortCollisions = filter (p: elem p sshPorts) publicTcpPorts;

  wgPortCollisions =
    concatLists (
      mapAttrsToList (
        n: v:
        optional (
          (v.listenPort or null) != null && toString v.listenPort == toString cfg.tunnel.port
        ) "networking.wireguard.interfaces.${n}"
      ) (config.networking.wireguard.interfaces or { })
    )
    ++ concatLists (
      mapAttrsToList (
        n: v:
        optional (
          (v.listenPort or null) != null && toString v.listenPort == toString cfg.tunnel.port
        ) "networking.wg-quick.interfaces.${n}"
      ) (config.networking.wg-quick.interfaces or { })
    )
    ++ concatLists (
      mapAttrsToList (
        n: v:
        let
          lp = v.wireguardConfig.ListenPort or null;
        in
        optional (lp != null && toString lp == toString cfg.tunnel.port) "systemd.network.netdevs.${n}"
      ) (config.systemd.network.netdevs or { })
    );

  netdevNames = map (nd: nd.netdevConfig.Name or "") (
    attrValues (config.systemd.network.netdevs or { })
  );
  interfaceCollidesDeclared =
    ((config.networking.interfaces or { }) ? ${cfg.tunnel.interface})
    || ((config.networking.wireguard.interfaces or { }) ? ${cfg.tunnel.interface})
    || ((config.networking.wg-quick.interfaces or { }) ? ${cfg.tunnel.interface})
    || elem cfg.tunnel.interface netdevNames;

  formatPrefixOverlaps = concatMapStringsSep ", " (o: "${o.prefix} on ${o.interface}");
  prefixOverlapsFor =
    target:
    wg.declaredIPv4PrefixOverlaps {
      interfaces = config.networking.interfaces or { };
      excludeInterface = cfg.tunnel.interface;
      inherit target;
    };
  relayAddressPrefixOverlaps = prefixOverlapsFor cfg.tunnel.address;
  tunnelPrefixOverlapAssertions = concatMap (
    t:
    let
      overlaps = prefixOverlapsFor t.address;
    in
    optional (overlaps != [ ]) {
      assertion = false;
      message = "services.tender-stack.relay.tunnels.${t.name}.address (${t.address}) falls inside declared interface prefix(es) ${formatPrefixOverlaps overlaps}: set a non-overlapping IPv4 address in services.tender-stack.relay.tunnels.${t.name}.address and that origin's services.tender-stack.relay-client.address (plus that origin's services.tender-stack.proxy.bindAddresses and proxyProtocol.bindAddresses if used), or change the conflicting networking.interfaces.*.ipv4.addresses entry (changing a live LAN or VPC address can cut off remote access).";
    }
  ) tunnelList;

  badTcpCaps = map (
    f:
    "${f.tunnelName}:${toString f.listenPort} (maxConnsPerIp=${toString f.maxConnsPerIp} > maxConns=${toString f.maxConns})"
  ) (filter (f: f.maxConnsPerIp > f.maxConns) allTcpForwards);

  badTcpV6Caps =
    map
      (
        f:
        "${f.tunnelName}:${toString f.listenPort} (maxConnsPerIp=${toString f.maxConnsPerIp}, maxConnsPerIPv6Prefix48=${toString f.maxConnsPerIPv6Prefix48}, ipv6MaxConns=${toString f.ipv6MaxConns})"
      )
      (
        filter (
          f:
          f.enableIPv6
          && !(f.maxConnsPerIp <= f.maxConnsPerIPv6Prefix48 && f.maxConnsPerIPv6Prefix48 <= f.ipv6MaxConns)
        ) allTcpForwards
      );

  sniRoutesFile = pkgs.writeText "tender-stack-relay-sni.map" (
    concatMapStringsSep "\n" (e: "${e.host} ${e.backend}") sniEntries
    + optionalString (sniEntries != [ ]) "\n"
  );

  totalMaxConns =
    cfg.https.maxConns * (if cfg.enableIPv6 then 2 else 1)
    + foldl' (acc: f: acc + f.maxConns + (if f.enableIPv6 then f.ipv6MaxConns else 0)) 0 allTcpForwards;

  httpsFrontends =
    let
      mkHttpsFrontend =
        {
          name,
          bindLine,
          tableType,
          trackExpr,
        }:
        ''
          frontend ${name}
            bind ${bindLine}
            maxconn ${toString cfg.https.maxConns}
            stick-table type ${tableType} size 100k expire 30s store conn_cur,conn_rate(10s)
            tcp-request connection track-sc0 ${trackExpr}
            tcp-request connection reject if { sc_conn_cur(0) gt ${toString cfg.https.maxConnsPerIp} }
            tcp-request connection reject if { sc_conn_rate(0) gt ${toString cfg.https.connRatePer10s} }
            tcp-request inspect-delay ${toString cfg.https.inspectDelay}s
            tcp-request content accept if { req.ssl_hello_type 1 } { req.ssl_sni,lower,map(${sniRoutesFile}) -m found }
            tcp-request content reject
            use_backend %[req.ssl_sni,lower,map(${sniRoutesFile})]
        '';
    in
    mkHttpsFrontend {
      name = "https-in-v4";
      bindLine = "0.0.0.0:443";
      tableType = "ip";
      trackExpr = "src";
    }
    + optionalString cfg.enableIPv6 (
      "\n"
      + mkHttpsFrontend {
        name = "https-in-v6";
        # Separate v6only socket prevents IPv4 clients mapping to ::ffff:0:0/96 inside PROXY v2.
        bindLine = "[::]:443 v6only";
        tableType = "ipv6";
        trackExpr = "src,ipmask(32,64)";
      }
    );

  httpsBackends = concatMapStringsSep "\n" (t: ''
    backend https-to-${t.name}
      mode tcp
      server origin ${t.address}:${toString t.httpsTargetPort} source ${cfg.tunnel.address} send-proxy-v2
  '') (filter (t: t.sniNames != [ ]) tunnelList);

  tcpSections = concatMapStringsSep "\n" (
    f:
    let
      base = "tcp-${f.tunnelName}-${toString f.listenPort}";
    in
    ''
      frontend ${base}-v4
        bind 0.0.0.0:${toString f.listenPort}
        maxconn ${toString f.maxConns}
        stick-table type ip size 100k expire 30s store conn_cur,conn_rate(10s)
        tcp-request connection track-sc0 src
        tcp-request connection reject if { sc_conn_cur(0) gt ${toString f.maxConnsPerIp} }
        tcp-request connection reject if { sc_conn_rate(0) gt ${toString f.connRatePer10s} }
        default_backend ${base}
    ''
    + optionalString f.enableIPv6 ''

      backend ${base}-v6-p48
        stick-table type ipv6 size 100k expire 30s store conn_cur

      frontend ${base}-v6
        bind [::]:${toString f.listenPort} v6only
        maxconn ${toString f.ipv6MaxConns}
        stick-table type ipv6 size 100k expire 30s store conn_cur,conn_rate(10s)
        tcp-request connection track-sc0 src,ipmask(32,64)
        tcp-request connection track-sc1 src,ipmask(32,48) table ${base}-v6-p48
        tcp-request connection reject if { sc_conn_cur(0) gt ${toString f.maxConnsPerIp} }
        tcp-request connection reject if { sc_conn_rate(0) gt ${toString f.connRatePer10s} }
        tcp-request connection reject if { sc_conn_cur(1) gt ${toString f.maxConnsPerIPv6Prefix48} }
        default_backend ${base}
    ''
    + ''

      backend ${base}
        mode tcp
        server origin ${f.tunnelAddress}:${toString f.targetPort} source ${cfg.tunnel.address}
    ''
  ) allTcpForwards;

  # nixpkgs services.haproxy opens the global section before services.haproxy.config.
  haproxyConfig = ''
      maxconn ${toString totalMaxConns}
      hard-stop-after 30s

    defaults
      mode tcp
      timeout connect 5s
      timeout client 10m
      timeout server 10m
      timeout client-fin 30s

    ${httpsFrontends}
    ${optionalString (httpsBackends != "") "\n${httpsBackends}"}
    ${optionalString (tcpSections != "") "\n${tcpSections}"}
  '';

  missingKeyRemedy =
    if autoKey then
      "restore ${toString keyFile} from backup or leave it absent to generate a new WireGuard identity (update serverPublicKey on every origin from tender-stack-relay-pubkey), then run systemctl restart tender-stack-relay-key.service tender-stack-relay-wg.service"
    else
      "check services.tender-stack.relay.tunnel.privateKeyFile (${toString cfg.tunnel.privateKeyFile}) and run systemctl restart tender-stack-relay-wg.service";

  malformedKeyRemedy =
    if autoKey then
      "restore ${toString keyFile} from backup or move it aside (moving aside generates a new WireGuard identity; update serverPublicKey on every origin from tender-stack-relay-pubkey), then run systemctl restart tender-stack-relay-key.service tender-stack-relay-wg.service"
    else
      "check services.tender-stack.relay.tunnel.privateKeyFile (${toString cfg.tunnel.privateKeyFile}) and run systemctl restart tender-stack-relay-wg.service";

  wgSetupScript = pkgs.writeShellScript "tender-stack-relay-wg-up" ''
    set -euo pipefail
    ip_bin=${escapeShellArg (getExe' pkgs.iproute2 "ip")}
    nft_bin=${escapeShellArg (getExe' pkgs.nftables "nft")}
    wg_bin=${escapeShellArg (getExe' pkgs.wireguard-tools "wg")}
    jq_bin=${escapeShellArg (getExe' pkgs.jq "jq")}
    iface=${escapeShellArg cfg.tunnel.interface}
    alias_tag=${escapeShellArg linkAlias}
    key="$CREDENTIALS_DIRECTORY/wg-private-key"
    malformed_remedy=${escapeShellArg malformedKeyRemedy}

    if ! self_pubkey=$("$wg_bin" pubkey < "$key" 2>/dev/null) || [ -z "$self_pubkey" ]; then
      echo "tender-stack-relay-wg: private key at ${toString keyFile} is not a valid WireGuard key; $malformed_remedy" >&2
      exit 1
    fi
    ${concatMapStringsSep "\n    " (t: ''
      if [ "$self_pubkey" = ${escapeShellArg t.publicKey} ]; then
        echo "tender-stack-relay-wg: tunnel ${t.name} publicKey matches this relay's own WireGuard public key; set services.tender-stack.relay.tunnels.${t.name}.publicKey to the origin's key from tender-stack-relay-client-pubkey" >&2
        exit 1
      fi
    '') tunnelList}

    # nftables.service uses RemainAfterExit+reloadIfChanged (specs/upstream-evidence.md), so verify our table is loaded.
    if ! table_out=$("$nft_bin" list table inet tender-stack-relay 2>/dev/null) || [[ $table_out != *"\"$iface\""* ]]; then
      echo "tender-stack-relay-wg: nftables isolation table inet tender-stack-relay for $iface is not loaded; inspect journalctl -u nftables.service and run systemctl reload nftables.service, then systemctl restart tender-stack-relay-wg.service" >&2
      exit 1
    fi
    ${concatMapStringsSep "\n    " (t: ''
      if ! ${escapeShellArg (getExe' pkgs.gnugrep "grep")} -qE ${escapeShellArg "(^|[^0-9.])${replaceStrings [ "." ] [ "\\." ] t.address}($|[^0-9.])"} <<< "$table_out"; then
        echo "tender-stack-relay-wg: nftables isolation table inet tender-stack-relay is missing peer address ${t.address}; inspect journalctl -u nftables.service and run systemctl reload nftables.service, then systemctl restart tender-stack-relay-wg.service" >&2
        exit 1
      fi
    '') tunnelList}

    if details=$("$ip_bin" -j -d link show dev "$iface" 2>/dev/null); then
      kind=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].linkinfo.info_kind // ""' 2>/dev/null || true)
      alias=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].ifalias // ""' 2>/dev/null || true)
      if [ "$kind" = "wireguard" ] && [ "$alias" = "$alias_tag" ]; then
        "$ip_bin" link del dev "$iface"
      else
        echo "tender-stack-relay-wg: refusing to replace pre-existing interface $iface not created by this unit (note: relay nftables drop rules are active on $iface); choose a dedicated WireGuard name in services.tender-stack.relay.tunnel.interface, or check wg show $iface first, remove a stale link with ip link del dev $iface, then run systemctl restart tender-stack-relay-wg.service" >&2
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
      echo "tender-stack-relay-wg: failed to create WireGuard interface $iface ($err_out); ensure the kernel supports WireGuard (CONFIG_WIREGUARD, unavailable in some container VPSs)" >&2
      exit 1
    fi
    created=1
    "$ip_bin" link set dev "$iface" alias "$alias_tag"
    "$wg_bin" set "$iface" \
      private-key "$key" \
      listen-port ${toString cfg.tunnel.port}${
        concatMapStringsSep "" (
          t: " \\\n      peer ${escapeShellArg t.publicKey} allowed-ips ${escapeShellArg "${t.address}/32"}"
        ) tunnelList
      }
    "$ip_bin" address replace ${escapeShellArg "${cfg.tunnel.address}/32"} dev "$iface"
    if ! err_out=$("$ip_bin" link set dev "$iface" mtu ${toString cfg.tunnel.mtu} up 2>&1); then
      echo "tender-stack-relay-wg: failed to bring up $iface on UDP port ${toString cfg.tunnel.port} ($err_out); if another WireGuard interface already uses UDP port ${toString cfg.tunnel.port}, choose a distinct services.tender-stack.relay.tunnel.port" >&2
      exit 1
    fi
    ${concatMapStringsSep "\n    " (t: ''
      if ! err_out=$("$ip_bin" route add ${escapeShellArg "${t.address}/32"} dev "$iface" 2>&1); then
        echo "tender-stack-relay-wg: failed to add route ${t.address}/32 on $iface ($err_out); inspect ip route show ${t.address}, then assign a distinct IPv4 address in services.tender-stack.relay.tunnels.${t.name}.address and that origin's services.tender-stack.relay-client.address (or remove the conflicting route and run systemctl restart tender-stack-relay-wg.service)" >&2
        exit 1
      fi
    '') tunnelList}
    created=0
  '';

  wgTeardownScript = pkgs.writeShellScript "tender-stack-relay-wg-down" ''
    set -euo pipefail
    ip_bin=${escapeShellArg (getExe' pkgs.iproute2 "ip")}
    jq_bin=${escapeShellArg (getExe' pkgs.jq "jq")}
    iface=${escapeShellArg cfg.tunnel.interface}
    alias_tag=${escapeShellArg linkAlias}
    if details=$("$ip_bin" -j -d link show dev "$iface" 2>/dev/null); then
      kind=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].linkinfo.info_kind // ""' 2>/dev/null || true)
      alias=$(printf '%s\n' "$details" | "$jq_bin" -r '.[0].ifalias // ""' 2>/dev/null || true)
      if [ "$kind" = "wireguard" ] && [ "$alias" = "$alias_tag" ]; then
        "$ip_bin" link del dev "$iface" 2>/dev/null || true
      fi
    fi
  '';
in
{
  imports = [ ../backups.nix ];

  options.services.tender-stack.relay = {
    enable = mkEnableOption "VPS ingress relay (WireGuard + HAProxy L4 SNI passthrough and raw TCP forwarding). Enables `networking.nftables` by default (incompatible with iptables `networking.firewall.extraCommands` and may require intervention alongside Docker) and installs a host-wide `forward policy drop` chain (incompatible with container or Docker forwarding on the same host)";

    enableIPv6 = mkOption {
      type = types.bool;
      default = true;
      description = "Listen on `[::]:443` (`v6only`) alongside IPv4 `:443` for HTTPS SNI passthrough.";
    };

    https = {
      maxConns = mkOption {
        type = types.ints.positive;
        default = 2000;
        description = "Maximum concurrent connections per HTTPS frontend (`https-in-v4` and `https-in-v6`).";
      };

      maxConnsPerIp = mkOption {
        type = types.ints.positive;
        default = 50;
        description = "Maximum concurrent HTTPS connections per IPv4 `/32` or IPv6 `/64`.";
      };

      connRatePer10s = mkOption {
        type = types.ints.positive;
        default = 100;
        description = "Maximum new HTTPS connections per 10 s per IPv4 `/32` or IPv6 `/64`.";
      };

      inspectDelay = mkOption {
        type = types.ints.positive;
        default = 5;
        description = "Seconds HAProxy waits for a TLS ClientHello with SNI before closing the connection.";
      };
    };

    tunnel = {
      interface = mkOption {
        type = wg.wgInterfaceType;
        default = "wg-relay";
        description = "Dedicated WireGuard interface name starting with `wg` (must not name a `firewall.interfaces` NIC or another declared interface; note that the relay nftables drop rules also apply by interface name even if an undeclared existing `wg*` link causes setup to refuse takeover).";
      };

      address = mkOption {
        type = wg.ipv4UnicastType;
        default = "10.100.0.1";
        description = "Relay's WireGuard tunnel IPv4 address (outside any local LAN subnet). Used as HAProxy backend `source` and guarded against off-tunnel leakage.";
      };

      port = mkOption {
        type = types.port;
        default = 51820;
        description = "UDP port WireGuard listens on.";
      };

      mtu = mkOption {
        type = types.ints.between 1280 1420;
        default = 1280;
        description = "WireGuard interface MTU in bytes (1280 to 1420). Default 1280 clears PPPoE and LTE/CGNAT paths without PMTUD stalls.";
      };

      privateKeyFile = mkOption {
        type = types.nullOr wg.secretFileType;
        default = null;
        example = "/run/secrets/relay-wg.key";
        description = "Absolute path outside `/nix/store` (without `%`) to a pre-provisioned WireGuard private key. When null, a `0600` key is generated atomically in `/var/lib/tender-stack-relay/wireguard.key`. Changing this key changes the relay's public key (printed by `tender-stack-relay-pubkey`) and requires updating `serverPublicKey` on every origin.";
      };
    };

    firewall = {
      managed = mkOption {
        type = types.bool;
        default = true;
        description = "Require `networking.firewall.enable` and open public relay ports only on `firewall.interfaces`.";
      };

      interfaces = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "eth0" ];
        description = "Public interfaces whose firewall admits UDP `tunnel.port`, TCP 443, and declared `tcpForwards` ports. Leave empty only while closed or when an external firewall filters traffic.";
      };
    };

    tunnels = mkOption {
      type = types.attrsOf tunnelSubmodule;
      default = { };
      description = "Origin peers fronted by this relay. May be empty during initial VPS bootstrap before key exchange. Updating `tunnels` restarts `tender-stack-relay-wg.service` (dropping learned origin endpoints) and reloads `haproxy.service` (`hard-stop-after 30s`); active origins stay disconnected until their next handshake (up to 180 s plus `persistentKeepalive`, or immediately on restarting `tender-stack-relay-client-wg.service`).";
    };
  };

  config = mkIf cfg.enable {
    boot = {
      kernelModules = [ "wireguard" ];
      kernel.sysctl."net.ipv4.tcp_syncookies" = mkDefault 1;
    };

    services = {
      haproxy = {
        enable = true;
        config = haproxyConfig;
      };

      tender-stack.internal.stateDirectories =
        optional autoKey "/var/lib/${stateDirName}" ++ optional autoKey "/var/lib/private/${stateDirName}";
    };

    networking = {
      dhcpcd.denyInterfaces = [ cfg.tunnel.interface ];

      nftables = {
        enable = mkDefault true;
        tables.tender-stack-relay = {
          family = "inet";
          content = ''
            chain input {
              type filter hook input priority filter - 10; policy accept;
              iifname "${cfg.tunnel.interface}" ct state established,related accept
              iifname "${cfg.tunnel.interface}" drop
            }

            chain forward {
              type filter hook forward priority filter - 10; policy drop;
            }

            chain output {
              type filter hook output priority filter - 10; policy accept;
              ${optionalString (tunnelAddresses != [ ]) ''
                oifname != "${cfg.tunnel.interface}" ip daddr { ${concatStringsSep ", " tunnelAddresses} } counter drop
              ''}
            }
          '';
        };
      };

      firewall = {
        logRefusedConnections = mkDefault false;
        logRefusedPackets = mkDefault false;
        logReversePathDrops = mkDefault false;
        interfaces = genAttrs cfg.firewall.interfaces (_: {
          allowedTCPPorts = publicTcpPorts;
          allowedUDPPorts = [ cfg.tunnel.port ];
        });
      };
    };

    systemd = {
      network.networks."10-tender-stack-relay" =
        mkIf (config.networking.useNetworkd || config.systemd.network.enable)
          {
            matchConfig.Name = cfg.tunnel.interface;
            linkConfig.Unmanaged = true;
          };

      services = {
        tender-stack-relay-wg = {
          description = "WireGuard tunnel interface for tender-stack relay (${cfg.tunnel.interface})";
          after = [
            "network-pre.target"
            "nftables.service"
          ]
          ++ optional autoKey "tender-stack-relay-key.service";
          requires = [
            "nftables.service"
          ]
          ++ optional autoKey "tender-stack-relay-key.service";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = hardening // {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = wgSetupScript;
            ExecStopPost = wgTeardownScript;
            DynamicUser = true;
            LoadCredential = "wg-private-key:${keyFile}";
            CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
            AmbientCapabilities = [ "CAP_NET_ADMIN" ];
            RestrictAddressFamilies = [ "AF_NETLINK" ];
            SystemCallFilter = hardening.SystemCallFilter ++ [ "~@resources" ];
          };
        };

        haproxy = {
          after = [ "tender-stack-relay-wg.service" ];
          wants = [ "tender-stack-relay-wg.service" ];
          # nixpkgs' haproxy.service invokes fixed /etc/haproxy.cfg with no reloadTriggers.
          reloadTriggers = [ config.environment.etc."haproxy.cfg".source ];
          serviceConfig =
            (removeAttrs hardening [
              "CapabilityBoundingSet"
              "NoNewPrivileges"
              "ProtectControlGroups"
              "ProtectHome"
              "ProtectKernelModules"
              "ProtectKernelTunables"
              "ProtectSystem"
              "SystemCallFilter"
            ])
            // {
              CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
              RestrictAddressFamilies = [
                "AF_INET"
                "AF_INET6"
                "AF_UNIX"
              ];
              # HAProxy 3.5.0 calls opportunistic chroot(".") on worker startup (specs/upstream-evidence.md); without CAP_SYS_CHROOT it returns EPERM instead of SIGSYS.
              SystemCallFilter = mkForce (hardening.SystemCallFilter ++ [ "chroot" ]);
            };
        };
      }
      // optionalAttrs autoKey {
        tender-stack-relay-key = wg.mkKeygenService {
          inherit stateDirName;
          wgUnit = "tender-stack-relay-wg";
          description = "Generate WireGuard private key for tender-stack relay";
        };
      };
    };

    environment.systemPackages = [
      pkgs.wireguard-tools
      (wg.mkPubkeyWrapper {
        name = "tender-stack-relay-pubkey";
        inherit keyFile;
        missingRemedy = missingKeyRemedy;
        malformedRemedy = malformedKeyRemedy;
      })
    ];

    warnings =
      optional (tunnelList != [ ] && cfg.firewall.managed && cfg.firewall.interfaces == [ ])
        "services.tender-stack.relay.tunnels is configured with firewall.managed = true, but services.tender-stack.relay.firewall.interfaces is empty; inbound UDP and TCP relay traffic will remain blocked until firewall.interfaces names the public NIC.";

    assertions = [
      {
        assertion = config.networking.nftables.enable;
        message = "services.tender-stack.relay requires networking.nftables.enable = true for mandatory tunnel isolation and off-tunnel PROXY leak prevention: enable networking.nftables.";
      }
      {
        assertion =
          !config.networking.firewall.logRefusedConnections
          && !config.networking.firewall.logRefusedPackets
          && !config.networking.firewall.logReversePathDrops;
        message = "services.tender-stack.relay requires networking.firewall.logRefusedConnections, logRefusedPackets, and logReversePathDrops to be false so the relay does not log client IP addresses: set all three to false.";
      }
      {
        assertion = !(config.services.tender-stack.proxy.enable or false);
        message = "services.tender-stack.relay cannot be enabled on the same host as services.tender-stack.proxy (both bind port 443): run relay on the VPS and proxy on the origin.";
      }
      {
        assertion = !(elem cfg.tunnel.interface cfg.firewall.interfaces);
        message = "services.tender-stack.relay.tunnel.interface (${cfg.tunnel.interface}) cannot appear in services.tender-stack.relay.firewall.interfaces (that would drop all new inbound traffic on that interface): set tunnel.interface to a dedicated WireGuard name such as wg-relay.";
      }
      {
        assertion = !interfaceCollidesDeclared;
        message = "services.tender-stack.relay.tunnel.interface (${cfg.tunnel.interface}) collides with an existing interface in networking.interfaces, networking.wireguard.interfaces, networking.wg-quick.interfaces, or systemd.network.netdevs: choose a dedicated WireGuard interface name.";
      }
      {
        assertion =
          !(config.services.tender-stack.relay-client.enable or false)
          || cfg.tunnel.interface != config.services.tender-stack.relay-client.interface;
        message = "services.tender-stack.relay.tunnel.interface (${cfg.tunnel.interface}) collides with services.tender-stack.relay-client.interface: assign distinct WireGuard interface names.";
      }
      {
        assertion = !cfg.firewall.managed || config.networking.firewall.enable;
        message = "services.tender-stack.relay has firewall.managed = true, but networking.firewall.enable is false: enable networking.firewall or set services.tender-stack.relay.firewall.managed = false if an external firewall filters it.";
      }
      {
        assertion = cfg.firewall.managed || cfg.firewall.interfaces == [ ];
        message = "services.tender-stack.relay.firewall.interfaces cannot be set while firewall.managed is false: clear interfaces or set firewall.managed = true.";
      }
      {
        assertion = invalidTunnelNames == [ ];
        message = "services.tender-stack.relay.tunnels names must match ^[a-z0-9][a-z0-9-]{0,31}$: rename ${concatStringsSep ", " invalidTunnelNames} using lowercase letters, digits, and hyphens.";
      }
      {
        assertion = emptyTunnels == [ ];
        message = "services.tender-stack.relay.tunnels entries must declare at least one sniNames or tcpForwards entry: add routes to or remove ${concatStringsSep ", " emptyTunnels}.";
      }
      {
        assertion = relayAddressColliders == [ ];
        message = "services.tender-stack.relay.tunnels.${concatStringsSep ", " relayAddressColliders} peer address collides with services.tender-stack.relay.tunnel.address (${cfg.tunnel.address}): assign a distinct tunnel IPv4 address on both the relay and that origin's services.tender-stack.relay-client.address.";
      }
      {
        assertion = relayAddressPrefixOverlaps == [ ];
        message = "services.tender-stack.relay.tunnel.address (${cfg.tunnel.address}) falls inside declared interface prefix(es) ${formatPrefixOverlaps relayAddressPrefixOverlaps}: set a non-overlapping IPv4 address in services.tender-stack.relay.tunnel.address (and each origin's services.tender-stack.relay-client.serverAddress, plus services.tender-stack.proxy.proxyProtocol.trustedProxies if used), or change the conflicting networking.interfaces.*.ipv4.addresses entry (changing a live LAN or VPC address can cut off remote access).";
      }
    ]
    ++ tunnelPrefixOverlapAssertions
    ++ [
      {
        assertion = duplicateAddressDetails == [ ];
        message = "services.tender-stack.relay.tunnels peer addresses must be unique: duplicate ${concatStringsSep "; " duplicateAddressDetails}; assign each tunnel a distinct address and match each origin's services.tender-stack.relay-client.address.";
      }
      {
        assertion = duplicatePubkeyDetails == [ ];
        message = "services.tender-stack.relay.tunnels peer publicKeys must be unique: duplicate ${concatStringsSep "; " duplicatePubkeyDetails}; give each origin its own WireGuard key from tender-stack-relay-client-pubkey.";
      }
      {
        assertion = duplicateSniHosts == [ ];
        message = "services.tender-stack.relay sniNames must be unique across all tunnels (case-insensitive): duplicate ${concatStringsSep ", " duplicateSniHosts}; remove the duplicate entry from services.tender-stack.relay.tunnels.*.sniNames.";
      }
      {
        assertion = tcpPort443Tunnels == [ ];
        message = "services.tender-stack.relay tcpForwards in tunnel(s) ${concatStringsSep ", " tcpPort443Tunnels} cannot use listenPort 443, which is reserved for HTTPS SNI passthrough: choose another listenPort.";
      }
      {
        assertion = wgPortCollisions == [ ];
        message = "services.tender-stack.relay.tunnel.port (${toString cfg.tunnel.port}) collides with an existing WireGuard listener (${concatStringsSep ", " wgPortCollisions}): choose a distinct UDP port in services.tender-stack.relay.tunnel.port.";
      }
      {
        assertion = sshPortCollisions == [ ];
        message =
          "services.tender-stack.relay TCP port(s) ${
            concatMapStringsSep ", " toString sshPortCollisions
          } collide with services.openssh (ports or listenAddresses): "
          + (
            if sshPortCollisions == [ 443 ] then
              "move SSH to another port (confirm access on the new port before closing the current session)."
            else if elem 443 sshPortCollisions then
              "move SSH off port 443 (confirm access on the new port before closing the current session) and resolve any colliding tcpForwards listenPort."
            else
              "move SSH to another port (confirm access on the new port first) or change tcpForwards listenPort."
          );
      }
      {
        assertion = duplicateTcpPorts == [ ];
        message = "services.tender-stack.relay tcpForwards listenPorts must be unique across all tunnels: duplicate ${
          concatMapStringsSep ", " toString duplicateTcpPorts
        }; assign each forward a distinct listenPort.";
      }
      {
        assertion = cfg.https.maxConnsPerIp <= cfg.https.maxConns;
        message = "services.tender-stack.relay.https.maxConnsPerIp (${toString cfg.https.maxConnsPerIp}) must not exceed https.maxConns (${toString cfg.https.maxConns}): lower https.maxConnsPerIp or raise https.maxConns.";
      }
      {
        assertion = badTcpCaps == [ ];
        message = "services.tender-stack.relay tcpForwards maxConnsPerIp exceeds maxConns on ${concatStringsSep "; " badTcpCaps}: lower maxConnsPerIp or raise maxConns.";
      }
      {
        assertion = badTcpV6Caps == [ ];
        message = "services.tender-stack.relay tcpForwards with enableIPv6 = true must satisfy maxConnsPerIp <= maxConnsPerIPv6Prefix48 <= ipv6MaxConns on ${concatStringsSep "; " badTcpV6Caps}: raise maxConnsPerIPv6Prefix48 or ipv6MaxConns, or lower maxConnsPerIp.";
      }
    ];
  };
}
