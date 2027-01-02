# Spec: specs/deployment-and-bootstrap.md: the typed schema of tender-stack.toml and the cross-field rules its types cannot state.
{ lib, options }:
let
  inherit (lib) mkOption optional types;

  address = import ../address.nix lib;
  service = options.services.tender-stack;
  server = service.ldk-server.regtest;
  inherit (service) metrics proxy;
  inherit (metrics) vmagent;
  vssBackup = service.vss-server.regtest.backup;
  s3 = vssBackup.s3.type.getSubOptions [ ];

  # A submodule imports a string holding a path as a module. getSubModules is null because the module
  # system otherwise rebuilds the type from it, dropping the check (nixpkgs lib/modules.nix, fixupOptionType).
  table =
    tableOptions:
    types.addCheck (
      types.submodule { options = tableOptions; } // { getSubModules = null; }
    ) builtins.isAttrs;

  required = type: mkOption { inherit type; };
  withDefault = type: default: mkOption { inherit type default; };
  nullable = type: withDefault (types.nullOr type) null;
  optionalTable = tableOptions: nullable (table tableOptions);
  defaultedTable = tableOptions: withDefault (table tableOptions) { };

  certificates = {
    ssl_certificate = withDefault proxy.vss.regtest.sslCertificate.type null;
    ssl_certificate_key = withDefault proxy.vss.regtest.sslCertificateKey.type null;
  };
  vhost = {
    domain = required address.dnsHostnameType;
  }
  // certificates;

  interfaces = nullable (types.listOf types.str);
in
{
  type = table {
    schema_version = required (types.enum [ 1 ]);
    profile = required (
      types.enum [
        "private-node"
        "routing-node"
        "wallet-backend"
        "full-lsp"
      ]
    );
    network = required (
      types.enum [
        "mainnet"
        "mutinynet"
        "testnet4"
        "signet"
        "regtest"
      ]
    );

    host = defaultedTable {
      hostname = nullable (types.strMatching "[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?");
      hardened = withDefault types.bool true;
    };

    bitcoind = defaultedTable {
      txindex = nullable types.bool;
      db_cache = withDefault service.bitcoind.regtest.dbCache.type null;
      p2p = optionalTable {
        listen = nullable types.bool;
        port = nullable (types.ints.between 1 65535);
        bind = nullable (types.nonEmptyListOf address.ipType);
        firewall_interfaces = interfaces;
      };
    };

    node = optionalTable {
      alias = nullable (types.strMatching ".{1,32}");
      announcement_addresses = nullable server.announcementAddresses.type;
      bind_address = nullable address.ipType;
      firewall_interfaces = interfaces;
      log_level = nullable server.logLevel.type;
    };

    lsps2 = optionalTable {
      advertise_service = withDefault types.bool false;
      opening_fee_ppm = required server.lsps2.openingFeePpm.type;
      min_opening_fee_msat = required server.lsps2.minOpeningFeeMsat.type;
      min_payment_size_msat = required server.lsps2.minPaymentSizeMsat.type;
      max_payment_size_msat = required server.lsps2.maxPaymentSizeMsat.type;
      over_provisioning_ppm = required server.lsps2.overProvisioningPpm.type;
      min_channel_lifetime = nullable server.lsps2.minChannelLifetime.type;
      max_client_to_self_delay = nullable server.lsps2.maxClientToSelfDelay.type;
      client_trusts_lsp = nullable server.lsps2.clientTrustsLsp.type;
      disable_client_reserve = nullable server.lsps2.disableClientReserve.type;
      existing_client_buys = withDefault server.lsps2.existingClientBuys.type null;
      inbound_splice_min_depth = withDefault server.lsps2.inboundSpliceMinDepth.type null;
      require_token_file = withDefault server.lsps2.requireTokenFile.type null;
    };

    utxo_pool = optionalTable {
      enable = withDefault types.bool true;
      min_utxo_count = nullable server.utxoPool.minUtxoCount.type;
      target_utxo_count = nullable server.utxoPool.targetUtxoCount.type;
      target_utxo_sats = withDefault server.utxoPool.targetUtxoSats.type null;
      max_fee_rate_sat_per_vb = withDefault server.utxoPool.maxFeeRateSatPerVb.type null;
      max_total_fee_sats = nullable server.utxoPool.maxTotalFeeSats.type;
      max_daily_fee_sats = nullable server.utxoPool.maxDailyFeeSats.type;
      allow_split_last_confirmed_coin = nullable server.utxoPool.allowSplitLastConfirmedCoin.type;
      interval = nullable server.utxoPool.interval.type;
      dry_run = nullable server.utxoPool.dryRun.type;
    };

    wallet_backend = optionalTable {
      fulcrum = defaultedTable { enable = withDefault types.bool false; };
      rgs = defaultedTable {
        enable = nullable types.bool;
        peers = nullable service.rgs.regtest.peers.type;
        snapshot_interval = nullable service.rgs.regtest.snapshotInterval.type;
        pruning = optionalTable {
          enable = nullable types.bool;
          max_channels = nullable types.ints.unsigned;
          max_nodes = nullable (types.either (types.enum [ 0 ]) (types.ints.between 2 2147483647));
          min_capacity_sats = nullable types.ints.unsigned;
          pinned_nodes = nullable service.rgs.regtest.pruning.pinnedNodes.type;
          hysteresis_bps = nullable service.rgs.regtest.pruning.hysteresisBps.type;
          disable_grace_secs = nullable service.rgs.regtest.pruning.disableGraceSecs.type;
          check_utxo_spentness = nullable types.bool;
          utxo_recheck_secs = nullable service.rgs.regtest.pruning.utxoRecheckSecs.type;
          utxo_exclusion_delay_blocks = nullable service.rgs.regtest.pruning.utxoExclusionDelayBlocks.type;
          utxo_max_new_absent_pct = nullable service.rgs.regtest.pruning.utxoMaxNewAbsentPct.type;
        };
      };
    };

    backup = optionalTable {
      type = withDefault (types.enum [
        "posix"
        "s3"
      ]) "posix";
      acknowledge_no_backup = withDefault types.bool false;
      directory = withDefault vssBackup.directory.type null;
      encryption = defaultedTable {
        enable = withDefault types.bool false;
        passphrase_file = withDefault vssBackup.encryption.passphraseFile.type null;
      };
      s3 = optionalTable {
        bucket = required s3.bucket.type;
        endpoint = required s3.endpoint.type;
        region = required s3.region.type;
        key_file = required s3.keyFile.type;
        secret_key_file = required s3.secretKeyFile.type;
        uri_style = withDefault s3.uriStyle.type "host";
        path_prefix = required (types.strMatching "(/[^/[:space:]=]+)+");
      };
    };

    proxy = optionalTable {
      enable = withDefault types.bool true;
      bind_addresses = nullable (types.nonEmptyListOf address.ipType);
      firewall_interfaces = interfaces;
      http_redirect = nullable types.bool;
      acme = defaultedTable {
        enable = withDefault types.bool true;
        email = nullable types.nonEmptyStr;
        accept_terms = withDefault types.bool false;
        dns_provider = nullable types.nonEmptyStr;
        environment_file = withDefault proxy.acme.environmentFile.type null;
      };
      vss = optionalTable (
        vhost
        // {
          max_request_body_size = withDefault (types.ints.between 1 1073741824) 16777216;
        }
      );
      esplora = optionalTable vhost;
      rgs = optionalTable vhost;
    };

    metrics = optionalTable {
      node_exporter_port = nullable types.port;
      remote_write_url = withDefault vmagent.remoteWrite.url.type null;
      remote_write_bearer_token_file = withDefault vmagent.remoteWrite.bearerTokenFile.type null;
      scrape_interval = nullable vmagent.scrapeInterval.type;
      max_disk_usage_per_url = nullable vmagent.maxDiskUsagePerUrl.type;
      external_labels = withDefault (types.attrsOf types.str) { };
    };

    peers = withDefault (types.listOf (table {
      uri = required address.peerUriType;
      capacity_sats = required (types.ints.between 1000 100000000000);
      announce = nullable types.bool;
      min_channel_sats = nullable (types.ints.between 1000 100000000000);
    })) [ ];
  };

  # One message per broken rule, over a value of `type` alone: reading `config` here would recurse.
  problems =
    d:
    let
      inherit (d) profile network;
      isPrivate = profile == "private-node";
      isWallet = profile == "wallet-backend";
      isNode = isPrivate || profile == "routing-node";
      isFull = profile == "full-lsp";

      rule = broken: message: optional broken "tender-stack.toml: ${message}";
      walletOnly =
        name:
        rule (isNode && d.${name} != null)
          "[${name}] is not allowed with profile = \"${profile}\": use wallet-backend or full-lsp, or remove it.";

      rgsEnable = d.wallet_backend.rgs.enable or null;
      rgsPeers = d.wallet_backend.rgs.peers or null;
      rgsSnapshotInterval = d.wallet_backend.rgs.snapshot_interval or null;
      rgsPruning = d.wallet_backend.rgs.pruning or null;
      rgsOff = rgsEnable == false || (rgsEnable == null && (network == "regtest" || network == "signet"));
      rgsPruningOpts = if network != "testnet4" then service.rgs.${network}.pruning else null;
      pruningDefaultOn = rgsPruningOpts != null && rgsPruningOpts.enable.default;
      pruningEnable =
        if rgsPruning != null && rgsPruning.enable != null then rgsPruning.enable else pruningDefaultOn;
      pruningMaxChannels =
        if rgsPruning != null && rgsPruning.max_channels != null then
          (if rgsPruning.max_channels == 0 then null else rgsPruning.max_channels)
        else if rgsPruningOpts != null then
          rgsPruningOpts.maxChannels.default
        else
          null;
      pruningMaxNodes =
        if rgsPruning != null && rgsPruning.max_nodes != null then
          (if rgsPruning.max_nodes == 0 then null else rgsPruning.max_nodes)
        else if rgsPruningOpts != null then
          rgsPruningOpts.maxNodes.default
        else
          null;
      pruningMinCap =
        if rgsPruning != null && rgsPruning.min_capacity_sats != null then
          rgsPruning.min_capacity_sats
        else
          0;
      pruningPinned =
        if rgsPruning != null && rgsPruning.pinned_nodes != null then rgsPruning.pinned_nodes else [ ];
      uniquePruningPinned = lib.unique pruningPinned;
      pruningHasKeys =
        rgsPruning != null
        && (
          rgsPruning.max_channels != null
          || rgsPruning.max_nodes != null
          || rgsPruning.min_capacity_sats != null
          || rgsPruning.pinned_nodes != null
          || rgsPruning.hysteresis_bps != null
          || rgsPruning.disable_grace_secs != null
          || rgsPruning.check_utxo_spentness != null
          || rgsPruning.utxo_recheck_secs != null
          || rgsPruning.utxo_exclusion_delay_blocks != null
          || rgsPruning.utxo_max_new_absent_pct != null
        );
      pruningOn = !isNode && network != "testnet4" && !rgsOff && rgsPruning != null && pruningEnable;

      acmeOn = (d.proxy.enable or false) && d.proxy.acme.enable;
      email = d.proxy.acme.email or null;
      provider = d.proxy.acme.dns_provider or null;
      isEmail =
        value:
        let
          parts = builtins.match "[^@[:space:]]+@([^@[:space:]]+)" value;
          domain = lib.head parts;
        in
        parts != null && address.isDnsHostname domain && lib.hasInfix "." domain;

      backup = d.backup or null;
      backupType = backup.type or null;
      ackNoBackup = backup.acknowledge_no_backup or false;
      encrypted = backup.encryption.enable or false;
      passphrase = backup.encryption.passphrase_file or null;

      utxoPool = d.utxo_pool or null;
      utxoPoolOn = isFull && utxoPool != null && utxoPool.enable;
      utxoMinCount =
        if utxoPool != null && utxoPool.min_utxo_count != null then
          utxoPool.min_utxo_count
        else
          server.utxoPool.minUtxoCount.default;
      utxoTargetCount =
        if utxoPool != null && utxoPool.target_utxo_count != null then
          utxoPool.target_utxo_count
        else
          server.utxoPool.targetUtxoCount.default;
      utxoMaxTotalFee =
        if utxoPool != null && utxoPool.max_total_fee_sats != null then
          utxoPool.max_total_fee_sats
        else
          server.utxoPool.maxTotalFeeSats.default;
      utxoMaxDailyFee =
        if utxoPool != null && utxoPool.max_daily_fee_sats != null then
          utxoPool.max_daily_fee_sats
        else
          server.utxoPool.maxDailyFeeSats.default;

      pushes = (d.metrics.remote_write_url or null) != null;
      labels = d.metrics.external_labels or { };
      needsRemoteWrite =
        key: set:
        rule (!pushes && set) "metrics.${key} requires metrics.remote_write_url: set it, or remove ${key}.";

      nodeId = peer: lib.head (lib.splitString "@" peer.uri);
      nodeIds = map nodeId d.peers;
      repeated = lib.unique (lib.filter (id: lib.count (other: other == id) nodeIds > 1) nodeIds);
      unannounced = isPrivate || (isFull && (d.node.alias or null) == null);
      peerRules =
        peer:
        let
          at = "[[peers]] ${nodeId peer}";
        in
        rule (peer.min_channel_sats != null && peer.capacity_sats < peer.min_channel_sats)
          "${at}: capacity_sats ${toString peer.capacity_sats} is below min_channel_sats ${toString peer.min_channel_sats}."
        ++
          rule (peer.announce == true && unannounced)
            "${at}: announce = true needs a node that can announce: set node.alias on routing-node or full-lsp, or remove announce.";
    in
    rule (network == "mainnet" && !isWallet)
      "network = \"mainnet\" is not offered with profile = \"${profile}\", since ldk-server has no mainnet instance: set network to mutinynet, testnet4, signet or regtest."
    ++ rule (
      profile == "routing-node" && (d.node.alias or null) == null
    ) "profile = \"routing-node\" requires node.alias: a node without one cannot announce a channel."
    ++
      rule (isPrivate && (d.node.alias or null) != null)
        "node.alias is not allowed with profile = \"private-node\", whose node stays unannounced: remove it, or set profile = \"routing-node\"."
    ++
      rule (isPrivate && (d.node.announcement_addresses or null) != null)
        "node.announcement_addresses is not allowed with profile = \"private-node\", whose node stays unannounced: remove it, or set profile = \"routing-node\"."
    ++
      rule (isWallet && d.node != null)
        "[node] is not allowed with profile = \"wallet-backend\", which runs no Lightning node: remove it."
    ++ rule (isFull && d.lsps2 == null) "profile = \"full-lsp\" requires [lsps2] with the fee terms."
    ++
      rule (isNode && d.lsps2 != null)
        "[lsps2] is not allowed with profile = \"${profile}\": only full-lsp serves LSPS2. Switching an existing full-lsp node off the fork onto upstream ldk-server is untested and unsafe (specs/ldk-server-fork.md), so a node that has run the fork keeps profile = \"full-lsp\"."
    ++ rule (
      isWallet && d.lsps2 != null
    ) "[lsps2] is not allowed with profile = \"wallet-backend\": only full-lsp serves LSPS2. Remove it."
    ++
      rule (!isFull && utxoPool != null)
        "[utxo_pool] is not allowed with profile = \"${profile}\": only full-lsp maintains an LSPS2 UTXO pool. Remove it."
    ++
      rule (utxoPoolOn && utxoPool.target_utxo_sats == null)
        "utxo_pool.target_utxo_sats is required when [utxo_pool] is enabled: set target_utxo_sats (10000 to 1000000000 sat, e.g. 500000), or set utxo_pool.enable = false."
    ++
      rule (utxoPoolOn && utxoPool.max_fee_rate_sat_per_vb == null)
        "utxo_pool.max_fee_rate_sat_per_vb is required when [utxo_pool] is enabled: set max_fee_rate_sat_per_vb (1 to 500 sat/vB, e.g. 25), or set utxo_pool.enable = false."
    ++
      rule (utxoPoolOn && utxoTargetCount <= utxoMinCount)
        "utxo_pool.target_utxo_count (${toString utxoTargetCount}) must exceed utxo_pool.min_utxo_count (${toString utxoMinCount}): raise target_utxo_count or lower min_utxo_count."
    ++
      rule (utxoPoolOn && utxoMaxDailyFee < utxoMaxTotalFee)
        "utxo_pool.max_daily_fee_sats (${toString utxoMaxDailyFee}) is below utxo_pool.max_total_fee_sats (${toString utxoMaxTotalFee}): raise max_daily_fee_sats or lower max_total_fee_sats."
    ++ walletOnly "wallet_backend"
    ++ walletOnly "backup"
    ++ walletOnly "proxy"
    ++
      rule
        (
          (d.lsps2.client_trusts_lsp or null) == true
          && (d.lsps2.existing_client_buys == null || d.lsps2.existing_client_buys == "splice_or_fail")
        )
        "lsps2.client_trusts_lsp = true requires lsps2.existing_client_buys = \"open\" or \"splice_or_open\": unset, it is \"splice_or_fail\", which the build refuses with client_trusts_lsp on."
    ++
      rule (network == "testnet4" && rgsEnable == true)
        "wallet_backend.rgs.enable = true is not allowed with network = \"testnet4\", which RGS does not serve: remove it."
    ++
      rule (network == "testnet4" && rgsPeers != null)
        "wallet_backend.rgs.peers is not allowed with network = \"testnet4\", which RGS does not serve: remove it."
    ++
      rule (network != "testnet4" && rgsPeers != null && rgsOff)
        "wallet_backend.rgs.peers is set while RGS is off: set wallet_backend.rgs.enable = true, or remove peers."
    ++
      rule (!isNode && network == "testnet4" && rgsSnapshotInterval != null)
        "wallet_backend.rgs.snapshot_interval is not allowed with network = \"testnet4\", which RGS does not serve: remove it."
    ++
      rule (!isNode && network != "testnet4" && rgsSnapshotInterval != null && rgsOff)
        "wallet_backend.rgs.snapshot_interval is set while RGS is off: set wallet_backend.rgs.enable = true, or remove snapshot_interval."
    ++
      rule (!isNode && network == "testnet4" && rgsPruning != null)
        "[wallet_backend.rgs.pruning] is not allowed with network = \"testnet4\", which RGS does not serve: remove it."
    ++
      rule (!isNode && network != "testnet4" && rgsPruning != null && rgsOff)
        "[wallet_backend.rgs.pruning] is set while RGS is off: set wallet_backend.rgs.enable = true, or remove [wallet_backend.rgs.pruning]."
    ++
      rule
        (
          !isNode
          && network != "testnet4"
          && !rgsOff
          && rgsPruning != null
          && rgsPruning.enable == null
          && !pruningDefaultOn
          && pruningHasKeys
        )
        "wallet_backend.rgs.pruning options are set on ${network}, where pruning defaults off: set wallet_backend.rgs.pruning.enable = true to activate them, set enable = false explicitly, or remove [wallet_backend.rgs.pruning]."
    ++
      rule (pruningOn && pruningMaxChannels == null && pruningMaxNodes == null && pruningMinCap == 0)
        "wallet_backend.rgs.pruning is enabled without any limit: set max_channels (> 0), max_nodes (>= 2), or min_capacity_sats (> 0), or set wallet_backend.rgs.pruning.enable = false."
    ++
      rule (pruningOn && pruningMaxNodes != null && builtins.length uniquePruningPinned > pruningMaxNodes)
        "wallet_backend.rgs.pruning.pinned_nodes lists ${toString (builtins.length uniquePruningPinned)} distinct nodes, exceeding wallet_backend.rgs.pruning.max_nodes (${toString pruningMaxNodes}): raise max_nodes (or set 0 for unbounded) or remove pinned_nodes entries."
    ++
      rule (pruningOn && builtins.length pruningPinned != builtins.length uniquePruningPinned)
        "wallet_backend.rgs.pruning.pinned_nodes contains duplicate public keys: keep each node public key at most once."
    ++
      rule (network == "mainnet" && isWallet && backup == null)
        "network = \"mainnet\" with profile = \"wallet-backend\" requires [backup] in tender-stack.toml because losing a mainnet VSS database loses every client's encrypted Lightning state: configure [backup] with directory (or type = \"s3\"), or set [backup] acknowledge_no_backup = true only for disposable test setups."
    ++
      rule
        (
          ackNoBackup
          && (
            backupType == "s3"
            || backup.directory != null
            || backup.s3 != null
            || encrypted
            || passphrase != null
          )
        )
        "backup.acknowledge_no_backup = true cannot be combined with backup.type = \"s3\", backup.directory, [backup.s3], or backup.encryption (leaving it set would silence the mainnet backup guard if backups are later disabled): remove acknowledge_no_backup to keep backups enabled, or remove the backup keys only for a disposable setup."
    ++ rule (!ackNoBackup && backupType == "posix" && backup.directory == null) (
      if network == "mainnet" then
        "backup.type = \"posix\" requires backup.directory so mainnet VSS state is backed up (losing a mainnet VSS database loses every client's encrypted Lightning state): set backup.directory, switch to backup.type = \"s3\" with [backup.s3] and [backup.encryption], or set backup.acknowledge_no_backup = true only for disposable test setups."
      else
        "backup.type = \"posix\" requires backup.directory."
    )
    ++ rule (
      !ackNoBackup && backupType == "posix" && backup.s3 != null
    ) "[backup.s3] is not allowed with backup.type = \"posix\": set backup.type = \"s3\", or remove it."
    ++ rule (
      !ackNoBackup && backupType == "s3" && backup.s3 == null
    ) "backup.type = \"s3\" requires [backup.s3]."
    ++ rule (
      !ackNoBackup && backupType == "s3" && !encrypted
    ) "backup.type = \"s3\" requires backup.encryption.enable = true."
    ++ rule (
      !ackNoBackup && backupType == "s3" && backup.directory != null
    ) "backup.directory is not allowed with backup.type = \"s3\": set backup.s3.path_prefix instead."
    ++ rule (
      !ackNoBackup && encrypted && passphrase == null
    ) "backup.encryption.enable = true requires backup.encryption.passphrase_file."
    ++
      rule (!ackNoBackup && !encrypted && passphrase != null)
        "backup.encryption.passphrase_file is set while backup.encryption.enable = false: set it to true, or remove passphrase_file."
    ++ rule (
      network == "testnet4" && (d.proxy.enable or false) && d.proxy.rgs != null
    ) "[proxy.rgs] is not allowed with network = \"testnet4\", which RGS does not serve: remove it."
    ++
      lib.concatMap
        (
          kind:
          let
            domain = d.proxy.${kind}.domain or null;
          in
          rule (acmeOn && domain != null && !lib.hasInfix "." domain)
            "proxy.${kind}.domain = \"${domain}\" is a single label: ACME needs a fully qualified domain name."
        )
        [
          "vss"
          "esplora"
          "rgs"
        ]
    ++ rule (
      acmeOn && email != null && !isEmail email
    ) "proxy.acme.email is not an address such as admin@example.com."
    ++ rule (
      acmeOn && provider != null && builtins.match "[A-Za-z0-9._-]+" provider == null
    ) "proxy.acme.dns_provider is not a lego provider code, such as cloudflare, route53 or rfc2136."
    ++
      rule (isWallet && d.peers != [ ])
        "[[peers]] is not allowed with profile = \"wallet-backend\", which runs no Lightning node: remove it."
    ++ lib.concatMap (
      id: rule true "[[peers]] lists node ${id} more than once: keep one entry for each node."
    ) repeated
    ++ lib.concatMap peerRules d.peers
    ++ lib.concatMap (key: needsRemoteWrite key ((d.metrics.${key} or null) != null)) [
      "remote_write_bearer_token_file"
      "scrape_interval"
      "max_disk_usage_per_url"
    ]
    ++ needsRemoteWrite "external_labels" (labels != { })
    ++ lib.concatLists (
      lib.mapAttrsToList (
        name: value:
        rule (
          builtins.match "[a-zA-Z][a-zA-Z0-9_]*" name == null
        ) "metrics.external_labels name \"${name}\" must be a letter, then letters, digits and '_'."
        ++ rule (
          builtins.match "[^[:cntrl:]]*" value == null
        ) "metrics.external_labels.${name} must hold no control character."
      ) labels
    );
}
