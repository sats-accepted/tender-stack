# Spec: specs/deployment-and-bootstrap.md: tender-stack status, one read-only command over the enabled services' units and state.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    concatLists
    filterAttrs
    getExe'
    mapAttrsToList
    mkEnableOption
    mkIf
    optional
    optionals
    ;

  cfg = config.services.tender-stack.status;
  stack = config.services.tender-stack;
  address = import ../address.nix lib;

  enabled = service: filterAttrs (_: c: c.enable) stack.${service};

  # The running system's wrappers, which each service installs.
  bin = name: "/run/current-system/sw/bin/${name}";
  hasLdkServerCap = c: cap: c.package.tender-stack.${cap} or false == true;

  durationSecs =
    s:
    let
      m = builtins.match "([1-9][0-9]*)(s|m|h)" s;
      n = lib.toInt (builtins.elemAt m 0);
      unit = builtins.elemAt m 1;
    in
    if unit == "s" then
      n
    else if unit == "m" then
      n * 60
    else
      n * 3600;

  daemon =
    kind: network: unit: extra:
    {
      unit = "${unit}.service";
      inherit kind network;
    }
    // extra;

  # A PostgreSQL or HTTP unit beside a service: its state alone.
  helper = unit: { unit = "${unit}.service"; };

  perNetwork = service: f: concatLists (mapAttrsToList f (enabled service));

  daemons =
    perNetwork "bitcoind" (
      net: _: [ (daemon "bitcoind" net "bitcoind-${net}" { cli = bin "bitcoin-cli-${net}"; }) ]
    )
    ++ perNetwork "esplora" (
      net: c: [ (daemon "esplora" net "esplora-${net}" { url = "http://${address.localTarget c}"; }) ]
    )
    ++ perNetwork "fulcrum" (net: _: [ (daemon "fulcrum" net "fulcrum-${net}" { }) ])
    ++ perNetwork "vss-server" (
      net: c: [
        (daemon "vss-server" net "vss-server-${net}" {
          pgbackrest = if c.backup.enable then bin "pgbackrest-vss-${net}-postgresql" else null;
        })
        (helper "vss-${net}-postgresql")
      ]
    )
    ++ perNetwork "rgs" (
      net: c:
      [
        (daemon "rgs" net "rgs-${net}" {
          update_time = "/var/lib/rgs-${net}/symlinks/update_time.txt";
          max_age_secs = c.freshnessCheck.maxAge;
          snapshot_stats = "/var/lib/rgs-${net}/symlinks/snapshot_stats.json";
          utxo_check_stats = "/var/lib/rgs-${net}/symlinks/utxo_check_stats.json";
        })
        (helper "rgs-${net}-postgresql")
      ]
      ++ optional c.http.enable (helper "rgs-${net}-http")
    )
    ++ perNetwork "ldk-server" (
      net: c: [
        (daemon "ldk-server" net "ldk-server-${net}" (
          {
            cli = bin "ldk-server-cli-${net}";
            funding_coins = hasLdkServerCap c "lsps2FundingCoins";
          }
          // lib.optionalAttrs c.utxoPool.enable {
            utxo_pool_status_file = "/var/lib/tender-stack-utxo-pool-${net}/last-run.json";
            utxo_pool_interval_secs = durationSecs c.utxoPool.interval;
          }
        ))
      ]
    )
    ++ optional (stack.proxy.enable or false) (helper "nginx")
    ++ optional (stack.relay.enable or false) (helper "haproxy")
    ++ optional (stack.relay.enable or false) (helper "tender-stack-relay-wg")
    ++ optional (stack.relay-client.enable or false) (helper "tender-stack-relay-client-wg")
    # tender-stack-metrics-collect runs this report, so watching it would report its own failure as the host's.
    ++ optional (stack.metrics.enable or false) (helper "tender-stack-node-exporter")
    ++ optional ((stack.metrics.enable or false) && (stack.metrics.vmagent.enable or false)) (
      helper "tender-stack-vmagent"
    );

  pair = unit: {
    service = "${unit}.service";
    timer = "${unit}.timer";
  };

  backupPairs =
    cluster: c:
    optionals c.backup.enable [
      (pair "${cluster}-backup")
      (pair "${cluster}-backup-check")
    ];

  proxyOn = stack.proxy.enable or false;

  checks =
    perNetwork "vss-server" (net: backupPairs "vss-${net}-postgresql")
    ++ perNetwork "rgs" (
      net: c: backupPairs "rgs-${net}-postgresql" c ++ [ (pair "rgs-${net}-freshness-check") ]
    )
    ++ perNetwork "ldk-server" (
      net: c: optionals c.utxoPool.enable [ (pair "tender-stack-utxo-pool-${net}") ]
    )
    ++ optional (proxyOn && (stack.proxy.acme.enable or false)) (pair "tender-stack-proxy-cert-check")
    ++ optional (stack.relay-client.enable or false) (pair "tender-stack-relay-client-check");

  pairingNetworks = lib.sort (a: b: a < b) (
    lib.unique (
      concatLists (
        map (s: lib.attrNames (enabled s)) [
          "esplora"
          "vss-server"
          "rgs"
          "ldk-server"
        ]
      )
    )
  );

  pairingEntry =
    net:
    let
      esploraCfg = stack.esplora.${net} or { enable = false; };
      vssCfg = stack.vss-server.${net} or { enable = false; };
      rgsCfg = stack.rgs.${net} or { enable = false; };
      ldkCfg = stack.ldk-server.${net} or { enable = false; };
      esplora =
        if !esploraCfg.enable then
          null
        else if proxyOn && (stack.proxy.esplora.${net}.enable or false) then
          "https://${stack.proxy.esplora.${net}.domain}"
        else
          "http://${address.localTarget esploraCfg}";
      vss =
        if !vssCfg.enable then
          null
        else if proxyOn && (stack.proxy.vss.${net}.enable or false) then
          "https://${stack.proxy.vss.${net}.domain}/vss"
        else
          "http://${address.localTarget vssCfg}/vss";
      rgs =
        if !rgsCfg.enable then
          null
        else if proxyOn && (stack.proxy.rgs.${net}.enable or false) then
          "https://${stack.proxy.rgs.${net}.domain}/snapshot/v2"
        else if rgsCfg.http.enable then
          "http://${address.localTarget rgsCfg}/snapshot/v2"
        else
          null;
      rgs_pruned = if rgs != null && rgsCfg.pruning.enable then "${rgs}/pruned" else null;
      lsp_address =
        if !ldkCfg.enable then
          null
        else if ldkCfg.announcementAddresses != [ ] then
          builtins.head ldkCfg.announcementAddresses
        else
          address.localTarget ldkCfg;
      lsps2_token_required =
        ldkCfg.enable && ldkCfg.lsps2.enable && ldkCfg.lsps2.requireTokenFile != null;
    in
    {
      network = net;
      inherit
        esplora
        vss
        rgs
        rgs_pruned
        lsp_address
        lsps2_token_required
        ;
    };

  pairing = lib.filter (
    p: p.esplora != null || p.vss != null || p.rgs != null || p.lsp_address != null
  ) (map pairingEntry pairingNetworks);

  relayTunnelTargets = optional (stack.relay.enable or false) {
    unit = "tender-stack-relay-wg.service";
    interface = stack.relay.tunnel.interface;
    addresses = [
      {
        label = "tunnel address";
        address = stack.relay.tunnel.address;
        options = "services.tender-stack.relay.tunnel.address (and each origin's services.tender-stack.relay-client.serverAddress, plus services.tender-stack.proxy.proxyProtocol.trustedProxies if used)";
      }
    ]
    ++ mapAttrsToList (name: t: {
      label = "tunnel ${name} peer address";
      inherit (t) address;
      options = "services.tender-stack.relay.tunnels.${name}.address and that origin's services.tender-stack.relay-client.address (plus that origin's services.tender-stack.proxy.bindAddresses and proxyProtocol.bindAddresses if used)";
    }) stack.relay.tunnels;
  };

  relayClientTunnelTargets = optional (stack.relay-client.enable or false) {
    unit = "tender-stack-relay-client-wg.service";
    interface = stack.relay-client.interface;
    addresses = [
      {
        label = "tunnel address";
        address = stack.relay-client.address;
        options = "services.tender-stack.relay-client.address and the relay's services.tender-stack.relay.tunnels.<name>.address (plus services.tender-stack.proxy.bindAddresses and proxyProtocol.bindAddresses if used)";
      }
      {
        label = "peer address";
        address = stack.relay-client.serverAddress;
        options = "services.tender-stack.relay-client.serverAddress, the relay's services.tender-stack.relay.tunnel.address, and serverAddress on every other origin of that relay (plus services.tender-stack.proxy.proxyProtocol.trustedProxies if used)";
      }
    ];
  };

  wireguardTunnels = relayTunnelTargets ++ relayClientTunnelTargets;

  manifest = {
    inherit daemons checks pairing;
    tools = {
      systemctl = getExe' config.systemd.package "systemctl";
      busctl = getExe' config.systemd.package "busctl";
    }
    // lib.optionalAttrs (wireguardTunnels != [ ]) {
      ip = getExe' pkgs.iproute2 "ip";
    };
  }
  // lib.optionalAttrs (wireguardTunnels != [ ]) {
    wireguard_tunnels = wireguardTunnels;
  };

in
{
  options.services.tender-stack.status.enable =
    mkEnableOption "`tender-stack status`, which reports the enabled services' unit health and state";

  config = mkIf cfg.enable {
    environment = {
      etc."tender-stack/status.json".source = pkgs.writeText "tender-stack-status.json" (
        builtins.toJSON manifest
      );
      systemPackages = [ stack.internal.packages.tender-stack ];
    };
  };
}
