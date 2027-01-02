# Spec: specs/deployment-and-bootstrap.md: one typed tender-stack.toml, interpreted into the profiles and service options.
{
  config,
  lib,
  options,
  pkgs,
  ...
}:
let
  inherit (lib)
    mkDefault
    mkIf
    mkOption
    mkOverride
    optionalAttrs
    types
    ;

  cfg = config.services.tender-stack.deployment;
  schema = import ./schema.nix { inherit lib options; };

  # No schema key starts with "_", and the module system would obey `_module` or `_type` from the file.
  reserved =
    value:
    if builtins.isAttrs value then
      lib.concatLists (
        lib.mapAttrsToList (name: child: lib.optional (lib.hasPrefix "_" name) name ++ reserved child) value
      )
    else if builtins.isList value then
      lib.concatMap reserved value
    else
      [ ];
  parse =
    file:
    let
      raw = builtins.fromTOML (builtins.readFile file);
      bad = reserved raw;
    in
    if bad == [ ] then raw else throw "tender-stack.toml: unknown key ${lib.concatStringsSep ", " bad}";

  d = if cfg.configFile != null then builtins.deepSeq cfg._settings cfg._settings else null;
  problems = if d == null then [ ] else schema.problems d;
  active = d != null && problems == [ ];

  # `value` is read only once `active` and `condition` hold, so it may reach into `d`.
  when = condition: value: mkIf (active && condition) (mkDefault value);
  setIf = condition: value: mkIf (active && condition && value != null) (mkDefault value);
  set = setIf true;

  is = profile: (d.profile or null) == profile;
  isPrivate = is "private-node";
  isRouting = is "routing-node";
  isWallet = is "wallet-backend";
  isFull = is "full-lsp";

  hasProxy = (d.proxy or null) != null;
  hasMetrics = (d.metrics or null) != null;
  pushes = (d.metrics.remote_write_url or null) != null;
  isS3 = (d.backup.type or null) == "s3";
  encrypted = d.backup.encryption.enable or false;

  backup = cluster: {
    enable = when isS3 true;
    type = when isS3 "s3";
    encryption = {
      enable = when encrypted true;
      passphraseFile = when encrypted d.backup.encryption.passphrase_file;
    };
    s3 = mkIf (active && isS3) (
      let
        inherit (d.backup) s3;
      in
      {
        bucket = mkDefault s3.bucket;
        endpoint = mkDefault s3.endpoint;
        region = mkDefault s3.region;
        keyFile = mkDefault s3.key_file;
        secretKeyFile = mkDefault s3.secret_key_file;
        uriStyle = mkDefault s3.uri_style;
        path = mkDefault "${s3.path_prefix}/${cluster}";
      }
    );
  };

  # Bootstrap manifest (specs/deployment-and-bootstrap.md), read only once `active` holds: `d` is null or unchecked before that.
  isNode = !isWallet;
  node = config.services.tender-stack.ldk-server.${d.network};
  alias = if isNode then node.alias else null;
  announced = peer: if peer.announce != null then peer.announce else alias != null;
  stateDirectory = "/var/lib/tender-stack-bootstrap/${d.network}";
  # The running system's wrappers, as the status manifest names them.
  bin = name: "/run/current-system/sw/bin/${name}";
  nodeBin = name: if isNode then bin "${name}-${d.network}" else null;
  manifest = {
    # ldk-node's `anchor_reserve_per_channel_sats` default.
    anchor_reserve_per_channel_sats = 25000;
    inherit (d) profile network;
    inherit alias;
    lsps2 =
      if isNode && node.lsps2.enable then
        {
          advertise_service = node.lsps2.advertiseService;
          opening_fee_ppm = node.lsps2.openingFeePpm;
          min_opening_fee_msat = node.lsps2.minOpeningFeeMsat;
          min_payment_size_msat = node.lsps2.minPaymentSizeMsat;
          max_payment_size_msat = node.lsps2.maxPaymentSizeMsat;
          over_provisioning_ppm = node.lsps2.overProvisioningPpm;
        }
      else
        null;
    peers = map (peer: peer // { announce = announced peer; }) d.peers;
    state_dir = stateDirectory;
    tools = {
      tender_stack = bin "tender-stack";
      bitcoin_cli = bin "bitcoin-cli-${d.network}";
      ldk_server_cli = nodeBin "ldk-server-cli";
      ldk_server_export_seed = nodeBin "ldk-server-export-seed";
    };
  };
  vhosts =
    kind: served:
    optionalAttrs (active && (d.proxy.${kind} or null) != null && served) {
      ${d.network} = {
        enable = mkDefault true;
        domain = mkDefault d.proxy.${kind}.domain;
        sslCertificate = set d.proxy.${kind}.ssl_certificate;
        sslCertificateKey = set d.proxy.${kind}.ssl_certificate_key;
      };
    };
in
{
  options.services.tender-stack.deployment = {
    configFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      example = lib.literalExpression "./tender-stack.toml";
      description = "The deployment's `tender-stack.toml` (specs/deployment-and-bootstrap.md). Its contents are copied to the Nix store, so it names secret files and holds no secret.";
    };

    _settings = mkOption {
      type = types.nullOr schema.type;
      default = null;
      internal = true;
    };
  };

  config = {
    services.tender-stack.deployment._settings = mkIf (cfg.configFile != null) (parse cfg.configFile);

    assertions =
      map (message: {
        assertion = false;
        inherit message;
      }) problems
      ++ lib.optionals active (
        [
          {
            assertion = config.services.tender-stack.status.enable;
            message = "tender-stack.toml: tender-stack bootstrap reads tender-stack status: set services.tender-stack.status.enable = true.";
          }
        ]
        ++ map (peer: {
          assertion = peer.announce != true || alias != null;
          message = "tender-stack.toml: [[peers]] ${peer.uri} has announce = true, but the node has no alias: set services.tender-stack.ldk-server.${d.network}.alias, or remove announce.";
        }) d.peers
      );

    environment = mkIf active {
      etc."tender-stack/bootstrap.json".source = pkgs.writeText "tender-stack-bootstrap.json" (
        builtins.toJSON manifest
      );
      systemPackages = [ config.services.tender-stack.internal.packages.tender-stack ];
    };

    # 900: above the mkDefault that cloud images and the VM test framework give it.
    networking.hostName = mkIf (active && d.host.hostname != null) (mkOverride 900 d.host.hostname);

    # Attribute names keyed by the network sit under optionalAttrs, and never under mkIf.
    services.tender-stack = {
      internal.stateDirectories = mkIf active [ stateDirectory ];

      profiles = {
        hardenedHost.enable = when true d.host.hardened;

        privateNode = {
          enable = when isPrivate true;
          network = when isPrivate d.network;
        };

        routingNode = {
          enable = when isRouting true;
          network = when isRouting d.network;
          alias = when isRouting d.node.alias;
          announcementAddresses = setIf isRouting (d.node.announcement_addresses or null);
        };

        walletBackend = {
          enable = when isWallet true;
          network = when isWallet d.network;
          fulcrum.enable = when ((d.wallet_backend or null) != null) d.wallet_backend.fulcrum.enable;
          rgs = {
            enable = setIf isWallet (d.wallet_backend.rgs.enable or null);
            peers = setIf isWallet (d.wallet_backend.rgs.peers or null);
          };
          backupDir = setIf isWallet (d.backup.directory or null);
        };

        fullLsp = {
          enable = when isFull true;
          network = when isFull d.network;
          alias = setIf isFull (d.node.alias or null);
          announcementAddresses = setIf isFull (d.node.announcement_addresses or null);
          rgs = {
            enable = setIf isFull (d.wallet_backend.rgs.enable or null);
            peers = setIf isFull (d.wallet_backend.rgs.peers or null);
          };
          backupDir = setIf isFull (d.backup.directory or null);
          lsps2 = {
            advertiseService = when isFull d.lsps2.advertise_service;
            openingFeePpm = when isFull d.lsps2.opening_fee_ppm;
            minOpeningFeeMsat = when isFull d.lsps2.min_opening_fee_msat;
            minPaymentSizeMsat = when isFull d.lsps2.min_payment_size_msat;
            maxPaymentSizeMsat = when isFull d.lsps2.max_payment_size_msat;
            overProvisioningPpm = when isFull d.lsps2.over_provisioning_ppm;
          };
        };
      };

      bitcoind = optionalAttrs active {
        ${d.network} = {
          txindex = set d.bitcoind.txindex;
          dbCache = set d.bitcoind.db_cache;
          p2p = {
            listen = set (d.bitcoind.p2p.listen or null);
            port = set (d.bitcoind.p2p.port or null);
            bind = set (d.bitcoind.p2p.bind or null);
            firewall.interfaces = set (d.bitcoind.p2p.firewall_interfaces or null);
          };
        };
      };

      ldk-server = optionalAttrs (active && d.network != "mainnet") {
        ${d.network} =
          let
            node = config.services.tender-stack.ldk-server.${d.network};
            # A definition left behind with lsps2 off would trip ldk-server's downgrade guard.
            term =
              key:
              let
                value = d.lsps2.${key} or null;
              in
              mkIf (value != null && node.lsps2.enable) (mkDefault value);
          in
          {
            bindAddress = set (d.node.bind_address or null);
            firewall.interfaces = set (d.node.firewall_interfaces or null);
            logLevel = set (d.node.log_level or null);
            lsps2 = {
              minChannelLifetime = term "min_channel_lifetime";
              maxClientToSelfDelay = term "max_client_to_self_delay";
              clientTrustsLsp = term "client_trusts_lsp";
              disableClientReserve = term "disable_client_reserve";
              existingClientBuys = term "existing_client_buys";
              inboundSpliceMinDepth = term "inbound_splice_min_depth";
              requireTokenFile = term "require_token_file";
            };
            utxoPool =
              let
                u = d.utxo_pool or null;
                poolTerm =
                  key:
                  let
                    value = if u == null then null else u.${key} or null;
                  in
                  mkIf (value != null && u.enable && node.lsps2.enable) (mkDefault value);
              in
              {
                enable = mkIf (u != null && node.lsps2.enable) (mkDefault u.enable);
                minUtxoCount = poolTerm "min_utxo_count";
                targetUtxoCount = poolTerm "target_utxo_count";
                targetUtxoSats = poolTerm "target_utxo_sats";
                maxFeeRateSatPerVb = poolTerm "max_fee_rate_sat_per_vb";
                maxTotalFeeSats = poolTerm "max_total_fee_sats";
                maxDailyFeeSats = poolTerm "max_daily_fee_sats";
                allowSplitLastConfirmedCoin = poolTerm "allow_split_last_confirmed_coin";
                interval = poolTerm "interval";
                dryRun = poolTerm "dry_run";
              };
          };
      };

      vss-server = optionalAttrs active {
        ${d.network} = {
          maxRequestBodySize = when (
            (d.proxy.enable or false) && d.proxy.vss != null
          ) d.proxy.vss.max_request_body_size;
          acknowledgeNoBackup = when (isWallet || isFull) (d.backup.acknowledge_no_backup or false);
          backup = backup "vss-${d.network}-postgresql";
        };
      };

      rgs = optionalAttrs (active && d.network != "testnet4") {
        ${d.network} =
          let
            p = d.wallet_backend.rgs.pruning or null;
            hasP = p != null;
          in
          {
            snapshotInterval = set (d.wallet_backend.rgs.snapshot_interval or null);
            backup = mkIf config.services.tender-stack.rgs.${d.network}.enable (
              backup "rgs-${d.network}-postgresql"
            );
            pruning = {
              enable = setIf hasP (p.enable or null);
              # TOML has no null; 0 maps to NixOS null (unbounded) and must bypass `set`, which drops null.
              maxChannels = mkIf (active && hasP && p.max_channels != null) (
                mkDefault (if p.max_channels == 0 then null else p.max_channels)
              );
              maxNodes = mkIf (active && hasP && p.max_nodes != null) (
                mkDefault (if p.max_nodes == 0 then null else p.max_nodes)
              );
              minCapacitySats = setIf hasP (p.min_capacity_sats or null);
              pinnedNodes = setIf hasP (p.pinned_nodes or null);
              hysteresisBps = setIf hasP (p.hysteresis_bps or null);
              disableGraceSecs = setIf hasP (p.disable_grace_secs or null);
              checkUtxoSpentness = setIf hasP (p.check_utxo_spentness or null);
              utxoRecheckSecs = setIf hasP (p.utxo_recheck_secs or null);
              utxoExclusionDelayBlocks = setIf hasP (p.utxo_exclusion_delay_blocks or null);
              utxoMaxNewAbsentPct = setIf hasP (p.utxo_max_new_absent_pct or null);
            };
          };
      };

      metrics = {
        enable = when hasMetrics true;
        nodeExporter.port = set (d.metrics.node_exporter_port or null);
        vmagent = {
          enable = when pushes true;
          remoteWrite = {
            url = set (d.metrics.remote_write_url or null);
            bearerTokenFile = set (d.metrics.remote_write_bearer_token_file or null);
          };
          scrapeInterval = set (d.metrics.scrape_interval or null);
          maxDiskUsagePerUrl = set (d.metrics.max_disk_usage_per_url or null);
          externalLabels = when (pushes && d.metrics.external_labels != { }) d.metrics.external_labels;
        };
      };

      proxy = {
        enable = when hasProxy d.proxy.enable;
        bindAddresses = set (d.proxy.bind_addresses or null);
        firewall.interfaces = set (d.proxy.firewall_interfaces or null);
        httpRedirect = set (d.proxy.http_redirect or null);
        acme = {
          enable = when hasProxy d.proxy.acme.enable;
          acceptTerms = when hasProxy d.proxy.acme.accept_terms;
          email = set (d.proxy.acme.email or null);
          dnsProvider = set (d.proxy.acme.dns_provider or null);
          environmentFile = set (d.proxy.acme.environment_file or null);
        };
        vss = vhosts "vss" true;
        esplora = vhosts "esplora" true;
        rgs = vhosts "rgs" (d.network != "testnet4");
      };
    };
  };
}
