# Spec: specs/deployment-and-bootstrap.md: what tender-stack.toml sets, what it refuses and how strictly it is typed, evaluated without a VM.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  evalNixos = import ./eval-nixos.nix pkgs;

  evalFile =
    configFile: extra:
    (evalNixos [
      module
      extra
      {
        services.tender-stack.deployment = { inherit configFile; };
        system.stateVersion = lib.trivial.release;
        fileSystems."/" = {
          device = "nodev";
          fsType = "tmpfs";
        };
      }
    ]).config;
  evalToml = toml: evalFile (builtins.toFile "tender-stack.toml" toml);
  fixture = name: evalFile (./fixtures + "/deployment-${name}.toml") { };

  failing = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
  accepts = toml: (builtins.tryEval (builtins.deepSeq (failing (evalToml toml { })) true)).success;

  enabled =
    c:
    lib.concatMap
      (
        service:
        map (net: "${service}.${net}") (
          lib.attrNames (lib.filterAttrs (_: v: v.enable) c.services.tender-stack.${service})
        )
      )
      [
        "bitcoind"
        "esplora"
        "fulcrum"
        "ldk-server"
        "rgs"
        "vss-server"
      ];

  head = profile: network: ''
    schema_version = 1
    profile = "${profile}"
    network = "${network}"
  '';

  lsps2 = ''
    [lsps2]
    opening_fee_ppm = 10000
    min_opening_fee_msat = 0
    min_payment_size_msat = 1010102
    max_payment_size_msat = 250000000
    over_provisioning_ppm = 1000000
  '';
  full = network: head "full-lsp" network + lsps2;
  wallet = head "wallet-backend";

  posix = ''
    [backup]
    directory = "/mnt/backup"
  '';
  encryption = ''
    [backup.encryption]
    enable = true
    passphrase_file = "/run/secrets/pass"
  '';
  s3Table = ''
    [backup.s3]
    bucket = "lsp-backups"
    endpoint = "s3.example.test"
    region = "us-east-1"
    key_file = "/run/secrets/key"
    secret_key_file = "/run/secrets/secret"
    path_prefix = "/node-a"
  '';
  s3 = ''
    [backup]
    type = "s3"
  ''
  + encryption
  + s3Table;

  vhost = kind: ''
    [proxy.${kind}]
    domain = "${kind}.example.test"
    ssl_certificate = "/etc/ssl/certs/${kind}.crt"
    ssl_certificate_key = "/run/secrets/${kind}.key"
  '';
  proxy = ''
    [proxy.acme]
    enable = false
  '';

  # A string naming a module file, where a table belongs.
  moduleString = builtins.unsafeDiscardStringContext (toString (builtins.toFile "module.nix" "{ }"));

  clientTrusts =
    buys:
    full "regtest"
    + ''
      client_trusts_lsp = true
      ${lib.optionalString (buys != null) "existing_client_buys = \"${buys}\""}
    '';

  notOffered =
    profile:
    "tender-stack.toml: network = \"mainnet\" is not offered with profile = \"${profile}\", since ldk-server has no mainnet instance: set network to mutinynet, testnet4, signet or regtest.";
  walletOnly =
    profile: name:
    "tender-stack.toml: [${name}] is not allowed with profile = \"${profile}\": use wallet-backend or full-lsp, or remove it.";
  forked =
    profile:
    "tender-stack.toml: [lsps2] is not allowed with profile = \"${profile}\": only full-lsp serves LSPS2. Switching an existing full-lsp node off the fork onto upstream ldk-server is untested and unsafe (specs/ldk-server-fork.md), so a node that has run the fork keeps profile = \"full-lsp\".";
  clientTrustsRefusal = "tender-stack.toml: lsps2.client_trusts_lsp = true requires lsps2.existing_client_buys = \"open\" or \"splice_or_open\": unset, it is \"splice_or_fail\", which the build refuses with client_trusts_lsp on.";
  testnet4Rgs =
    key:
    "tender-stack.toml: ${key} is not allowed with network = \"testnet4\", which RGS does not serve: remove it.";
  peersRefusal = "tender-stack.toml: wallet_backend.rgs.peers is set while RGS is off: set wallet_backend.rgs.enable = true, or remove peers.";

  peer = "02${lib.fixedWidthString 64 "0" ""}@127.0.0.1:9735";
  peers = ''
    peers = ["${peer}"]
  '';

  peerTable = keys: ''
    [[peers]]
    uri = "${peer}"
    capacity_sats = 100000
    ${keys}
  '';

  scenarios = import ./init-scenarios.nix;
  byName = f: cases: lib.listToAttrs (map (c: lib.nameValuePair c.name (f c)) cases);
  typeRefused = lib.filter (c: c.nixMessages == null) scenarios.sharedRefused;
  ruleRefused = lib.filter (c: c.nixMessages != null) scenarios.sharedRefused;

  metricsFacts =
    c:
    let
      inherit (c.services.tender-stack) metrics;
      inherit (metrics) vmagent;
    in
    if metrics.enable then
      {
        inherit (metrics.nodeExporter) port;
        vmagent = vmagent.enable;
        inherit (vmagent.remoteWrite) url bearerTokenFile;
        inherit (vmagent) scrapeInterval maxDiskUsagePerUrl externalLabels;
      }
    else
      null;

  # What an accepted tender-stack init scenario states it configures.
  initFacts =
    c:
    let
      file = fromTOML (builtins.readFile c.services.tender-stack.deployment.configFile);
      net = file.network;
      vss = c.services.tender-stack.vss-server.${net}.backup;
      inherit (c.services.tender-stack) proxy;
    in
    {
      enabled = enabled c;
      failing = failing c;
      metrics = metricsFacts c;
      # ldk-server has no mainnet instance.
      alias = c.services.tender-stack.ldk-server.${net}.alias or null;
      backup =
        if vss.enable then
          {
            inherit (vss) type directory;
            path = vss.s3.path or null;
            encrypted = vss.encryption.enable;
          }
        else
          null;
      proxy =
        if proxy.enable then
          {
            acme = proxy.acme.enable;
            domains = lib.mapAttrs (_: v: v.${net}.domain) (
              lib.filterAttrs (_: v: v.${net}.enable) {
                inherit (proxy) vss esplora rgs;
              }
            );
          }
        else
          null;
    };

  cliPackages = c: lib.filter (p: lib.getName p == "tender-stack") c.environment.systemPackages;
  manifestFile = c: c.environment.etc."tender-stack/bootstrap.json".source;
  manifestOf = c: builtins.fromJSON (builtins.unsafeDiscardStringContext (manifestFile c).text);

  # One file of each shape, whose manifest the built tender-stack bootstrap must read.
  manifests = map fixture [
    "full"
    "private"
    "wallet"
  ];

  # Each broken file, beside the messages it must be refused with.
  refused = {
    mainnetPrivate = [
      (head "private-node" "mainnet")
      [ (notOffered "private-node") ]
    ];
    mainnetRouting = [
      (head "routing-node" "mainnet" + "[node]\nalias = \"a\"\n")
      [ (notOffered "routing-node") ]
    ];
    mainnetFull = [
      (full "mainnet")
      [ (notOffered "full-lsp") ]
    ];
    routingWithoutAlias = [
      (head "routing-node" "regtest")
      [
        "tender-stack.toml: profile = \"routing-node\" requires node.alias: a node without one cannot announce a channel."
      ]
    ];
    privateAlias = [
      (head "private-node" "regtest" + "[node]\nalias = \"a\"\n")
      [
        "tender-stack.toml: node.alias is not allowed with profile = \"private-node\", whose node stays unannounced: remove it, or set profile = \"routing-node\"."
      ]
    ];
    privateAnnouncement = [
      (head "private-node" "regtest" + "[node]\nannouncement_addresses = []\n")
      [
        "tender-stack.toml: node.announcement_addresses is not allowed with profile = \"private-node\", whose node stays unannounced: remove it, or set profile = \"routing-node\"."
      ]
    ];
    walletNode = [
      (wallet "regtest" + "[node]\n")
      [
        "tender-stack.toml: [node] is not allowed with profile = \"wallet-backend\", which runs no Lightning node: remove it."
      ]
    ];
    fullWithoutTerms = [
      (head "full-lsp" "regtest")
      [ "tender-stack.toml: profile = \"full-lsp\" requires [lsps2] with the fee terms." ]
    ];
    privateTerms = [
      (head "private-node" "regtest" + lsps2)
      [ (forked "private-node") ]
    ];
    routingTerms = [
      (head "routing-node" "regtest" + "[node]\nalias = \"a\"\n" + lsps2)
      [ (forked "routing-node") ]
    ];
    walletTerms = [
      (wallet "regtest" + lsps2)
      [
        "tender-stack.toml: [lsps2] is not allowed with profile = \"wallet-backend\": only full-lsp serves LSPS2. Remove it."
      ]
    ];
    privateWalletTables = [
      (head "private-node" "regtest" + "[wallet_backend]\n[proxy]\n" + posix)
      (map (walletOnly "private-node") [
        "wallet_backend"
        "backup"
        "proxy"
      ])
    ];
    routingWalletTables = [
      (head "routing-node" "regtest" + "[node]\nalias = \"a\"\n[wallet_backend]\n[proxy]\n" + posix)
      (map (walletOnly "routing-node") [
        "wallet_backend"
        "backup"
        "proxy"
      ])
    ];
    clientTrustsUnset = [
      (clientTrusts null)
      [ clientTrustsRefusal ]
    ];
    clientTrustsSpliceOrFail = [
      (clientTrusts "splice_or_fail")
      [ clientTrustsRefusal ]
    ];
    testnet4Rgs = [
      (wallet "testnet4" + "[wallet_backend.rgs]\nenable = true\n")
      [ (testnet4Rgs "wallet_backend.rgs.enable = true") ]
    ];
    testnet4Peers = [
      (wallet "testnet4" + "[wallet_backend.rgs]\n" + peers)
      [ (testnet4Rgs "wallet_backend.rgs.peers") ]
    ];
    peersDisabled = [
      (wallet "mutinynet" + "[wallet_backend.rgs]\nenable = false\n" + peers)
      [ peersRefusal ]
    ];
    peersRegtestDefault = [
      (wallet "regtest" + "[wallet_backend.rgs]\n" + peers)
      [ peersRefusal ]
    ];
    peersSignetDefault = [
      (full "signet" + "[wallet_backend.rgs]\n" + peers)
      [ peersRefusal ]
    ];
    testnet4RgsSnapshotInterval = [
      (wallet "testnet4" + "[wallet_backend.rgs]\nsnapshot_interval = 3600\n")
      [ (testnet4Rgs "wallet_backend.rgs.snapshot_interval") ]
    ];
    snapshotIntervalDisabled = [
      (wallet "mutinynet" + "[wallet_backend.rgs]\nenable = false\nsnapshot_interval = 3600\n")
      [
        "tender-stack.toml: wallet_backend.rgs.snapshot_interval is set while RGS is off: set wallet_backend.rgs.enable = true, or remove snapshot_interval."
      ]
    ];
    snapshotIntervalRegtestDefault = [
      (wallet "regtest" + "[wallet_backend.rgs]\nsnapshot_interval = 3600\n")
      [
        "tender-stack.toml: wallet_backend.rgs.snapshot_interval is set while RGS is off: set wallet_backend.rgs.enable = true, or remove snapshot_interval."
      ]
    ];
    testnet4RgsPruning = [
      (wallet "testnet4" + "[wallet_backend.rgs.pruning]\nenable = false\n")
      [ (testnet4Rgs "[wallet_backend.rgs.pruning]") ]
    ];
    rgsPruningDisabled = [
      (
        wallet "mutinynet"
        + "[wallet_backend.rgs]\nenable = false\n[wallet_backend.rgs.pruning]\nenable = true\n"
      )
      [
        "tender-stack.toml: [wallet_backend.rgs.pruning] is set while RGS is off: set wallet_backend.rgs.enable = true, or remove [wallet_backend.rgs.pruning]."
      ]
    ];
    rgsPruningRegtestDefaultOff = [
      (wallet "regtest" + "[wallet_backend.rgs.pruning]\nenable = true\nmax_channels = 10\n")
      [
        "tender-stack.toml: [wallet_backend.rgs.pruning] is set while RGS is off: set wallet_backend.rgs.enable = true, or remove [wallet_backend.rgs.pruning]."
      ]
    ];
    rgsPruningPrivateNode = [
      (head "private-node" "regtest" + "[wallet_backend.rgs.pruning]\nenable = true\n")
      [ (walletOnly "private-node" "wallet_backend") ]
    ];
    rgsPruningMainnetNoLimit = [
      (wallet "mainnet" + posix + "[wallet_backend.rgs.pruning]\nmax_channels = 0\nmax_nodes = 0\n")
      [
        "tender-stack.toml: wallet_backend.rgs.pruning is enabled without any limit: set max_channels (> 0), max_nodes (>= 2), or min_capacity_sats (> 0), or set wallet_backend.rgs.pruning.enable = false."
      ]
    ];
    rgsPruningRegtestNoLimit = [
      (
        wallet "regtest"
        + "[wallet_backend.rgs]\nenable = true\n"
        + peers
        + "[wallet_backend.rgs.pruning]\nenable = true\n"
      )
      [
        "tender-stack.toml: wallet_backend.rgs.pruning is enabled without any limit: set max_channels (> 0), max_nodes (>= 2), or min_capacity_sats (> 0), or set wallet_backend.rgs.pruning.enable = false."
      ]
    ];
    rgsPruningRegtestOmittedEnable = [
      (
        wallet "regtest"
        + "[wallet_backend.rgs]\nenable = true\n"
        + peers
        + "[wallet_backend.rgs.pruning]\nmax_channels = 26000\n"
      )
      [
        "tender-stack.toml: wallet_backend.rgs.pruning options are set on regtest, where pruning defaults off: set wallet_backend.rgs.pruning.enable = true to activate them, set enable = false explicitly, or remove [wallet_backend.rgs.pruning]."
      ]
    ];
    rgsPruningPinnedExceedsMaxNodes = [
      (
        wallet "mutinynet"
        + ''
          [wallet_backend.rgs.pruning]
          max_nodes = 2
          pinned_nodes = [
            "02${lib.fixedWidthString 64 "1" ""}",
            "02${lib.fixedWidthString 64 "2" ""}",
            "03${lib.fixedWidthString 64 "3" ""}"
          ]
        ''
      )
      [
        "tender-stack.toml: wallet_backend.rgs.pruning.pinned_nodes lists 3 distinct nodes, exceeding wallet_backend.rgs.pruning.max_nodes (2): raise max_nodes (or set 0 for unbounded) or remove pinned_nodes entries."
      ]
    ];
    rgsPruningDuplicatePinned = [
      (
        wallet "mutinynet"
        + ''
          [wallet_backend.rgs.pruning]
          max_nodes = 2
          pinned_nodes = [
            "02${lib.fixedWidthString 64 "1" ""}",
            "02${lib.fixedWidthString 64 "1" ""}",
            "02${lib.fixedWidthString 64 "2" ""}"
          ]
        ''
      )
      [
        "tender-stack.toml: wallet_backend.rgs.pruning.pinned_nodes contains duplicate public keys: keep each node public key at most once."
      ]
    ];
    walletPeers = [
      (wallet "regtest" + peerTable "")
      [
        "tender-stack.toml: [[peers]] is not allowed with profile = \"wallet-backend\", which runs no Lightning node: remove it."
      ]
    ];
    posixWithoutDirectory = [
      (wallet "regtest" + "[backup]\n")
      [ "tender-stack.toml: backup.type = \"posix\" requires backup.directory." ]
    ];
    posixWithS3 = [
      (wallet "regtest" + posix + s3Table)
      [
        "tender-stack.toml: [backup.s3] is not allowed with backup.type = \"posix\": set backup.type = \"s3\", or remove it."
      ]
    ];
    s3WithoutTable = [
      (wallet "regtest" + "[backup]\ntype = \"s3\"\n" + encryption)
      [ "tender-stack.toml: backup.type = \"s3\" requires [backup.s3]." ]
    ];
    s3Plaintext = [
      (wallet "regtest" + "[backup]\ntype = \"s3\"\n" + s3Table)
      [ "tender-stack.toml: backup.type = \"s3\" requires backup.encryption.enable = true." ]
    ];
    s3WithDirectory = [
      (wallet "regtest" + "[backup]\ntype = \"s3\"\ndirectory = \"/mnt/backup\"\n" + encryption + s3Table)
      [
        "tender-stack.toml: backup.directory is not allowed with backup.type = \"s3\": set backup.s3.path_prefix instead."
      ]
    ];
    encryptionWithoutPassphrase = [
      (wallet "regtest" + posix + "[backup.encryption]\nenable = true\n")
      [ "tender-stack.toml: backup.encryption.enable = true requires backup.encryption.passphrase_file." ]
    ];
    passphraseWithoutEncryption = [
      (wallet "regtest" + posix + "[backup.encryption]\npassphrase_file = \"/run/secrets/pass\"\n")
      [
        "tender-stack.toml: backup.encryption.passphrase_file is set while backup.encryption.enable = false: set it to true, or remove passphrase_file."
      ]
    ];
    testnet4ProxyRgs = [
      (wallet "testnet4" + proxy + vhost "rgs")
      [ (testnet4Rgs "[proxy.rgs]") ]
    ];
    utxoPoolOnPrivate = [
      (
        head "private-node" "regtest"
        + "[utxo_pool]\ntarget_utxo_sats = 500000\nmax_fee_rate_sat_per_vb = 25\n"
      )
      [
        "tender-stack.toml: [utxo_pool] is not allowed with profile = \"private-node\": only full-lsp maintains an LSPS2 UTXO pool. Remove it."
      ]
    ];
    utxoPoolMissingRequired = [
      (full "regtest" + "[utxo_pool]\n")
      [
        "tender-stack.toml: utxo_pool.target_utxo_sats is required when [utxo_pool] is enabled: set target_utxo_sats (10000 to 1000000000 sat, e.g. 500000), or set utxo_pool.enable = false."
        "tender-stack.toml: utxo_pool.max_fee_rate_sat_per_vb is required when [utxo_pool] is enabled: set max_fee_rate_sat_per_vb (1 to 500 sat/vB, e.g. 25), or set utxo_pool.enable = false."
      ]
    ];
    utxoPoolTargetNotAboveMin = [
      (
        full "regtest"
        + ''
          [utxo_pool]
          min_utxo_count = 10
          target_utxo_count = 10
          target_utxo_sats = 500000
          max_fee_rate_sat_per_vb = 25
        ''
      )
      [
        "tender-stack.toml: utxo_pool.target_utxo_count (10) must exceed utxo_pool.min_utxo_count (10): raise target_utxo_count or lower min_utxo_count."
      ]
    ];
    utxoPoolDailyBelowTotal = [
      (
        full "regtest"
        + ''
          [utxo_pool]
          target_utxo_sats = 500000
          max_fee_rate_sat_per_vb = 25
          max_total_fee_sats = 60000
          max_daily_fee_sats = 50000
        ''
      )
      [
        "tender-stack.toml: utxo_pool.max_daily_fee_sats (50000) is below utxo_pool.max_total_fee_sats (60000): raise max_daily_fee_sats or lower max_total_fee_sats."
      ]
    ];
  };

  # Each rejected file, beside a twin that differs only in the mistake.
  strict =
    let
      off = head "wallet-backend" "regtest" + "[proxy]\nenable = false\n";
    in
    {
      unknownUnderDisabled = [
        (off + "[proxy.acme]\nnope = 1\n")
        (off + "[proxy.acme]\nenable = false\n")
      ];
      typeUnderDisabled = [
        (off + "http_redirect = \"no\"\n")
        (off + "http_redirect = false\n")
      ];
      unknownTopLevel = [
        (wallet "regtest" + "nope = 1\n")
        (wallet "regtest")
      ];
      schemaVersion = [
        (lib.replaceStrings [ "schema_version = 1" ] [ "schema_version = 2" ] (wallet "regtest"))
        (wallet "regtest")
      ];
      unknownPeerKey = [
        (head "private-node" "regtest" + peerTable "nope = 1")
        (head "private-node" "regtest" + peerTable "")
      ];
      stringForPeer = [
        (head "private-node" "regtest" + "peers = [\"${moduleString}\"]\n")
        (head "private-node" "regtest" + "peers = []\n")
      ];
      moduleKey = [
        (wallet "regtest" + "[_module]\ncheck = false\n")
        (wallet "regtest" + "[host]\n")
      ];
      stringForTable = [
        (wallet "regtest" + "host = \"${moduleString}\"\n")
        (wallet "regtest" + "[host]\n")
      ];
      stringForOptionalTable = [
        (wallet "regtest" + "backup = \"${moduleString}\"\n")
        (wallet "regtest")
      ];
      secretInStore = [
        (
          wallet "regtest"
          + posix
          + "[backup.encryption]\nenable = true\npassphrase_file = \"${moduleString}\"\n"
        )
        (wallet "regtest" + posix + encryption)
      ];
      rgsPruningMaxNodesOne = [
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\nmax_nodes = 1\n")
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\nmax_nodes = 2\n")
      ];
      rgsPruningMaxNodesTooLarge = [
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\nmax_nodes = 2147483648\n")
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\nmax_nodes = 2147483647\n")
      ];
      rgsPruningBadPubkey = [
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\npinned_nodes = [\"not-a-pubkey\"]\n")
        (
          wallet "mutinynet"
          + "[wallet_backend.rgs.pruning]\npinned_nodes = [\"02${lib.fixedWidthString 64 "a" ""}\"]\n"
        )
      ];
      rgsPruningHysteresisTooHigh = [
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\nhysteresis_bps = 10001\n")
        (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\nhysteresis_bps = 10000\n")
      ];
    };

  backupFacts =
    c: net:
    lib.genAttrs [ "vss-server" "rgs" ] (
      service:
      let
        inherit (c.services.tender-stack.${service}.${net}) backup;
      in
      {
        inherit (backup) enable type directory;
        inherit (backup.encryption) passphraseFile;
        encrypted = backup.encryption.enable;
        path = backup.s3.path or null;
      }
    );

  wrong = lib.runTests {
    testPrivateFixture = {
      expr =
        let
          c = fixture "private";
          node = c.services.tender-stack.ldk-server.regtest;
        in
        {
          enabled = enabled c;
          failing = failing c;
          inherit (node) alias;
          lsps2 = node.lsps2.enable;
          hardened = c.services.tender-stack.profiles.hardenedHost.enable;
          status = c.services.tender-stack.status.enable;
        };
      expected = {
        enabled = [
          "bitcoind.regtest"
          "ldk-server.regtest"
        ];
        failing = [ ];
        alias = null;
        lsps2 = false;
        hardened = true;
        status = true;
      };
    };

    testRoutingFixture = {
      expr =
        let
          c = fixture "routing";
        in
        {
          enabled = enabled c;
          failing = failing c;
          inherit (c.services.tender-stack.ldk-server.regtest) alias announcementAddresses;
        };
      expected = {
        enabled = [
          "bitcoind.regtest"
          "ldk-server.regtest"
        ];
        failing = [ ];
        alias = "routing";
        announcementAddresses = [ "203.0.113.10:9735" ];
      };
    };

    testWalletFixture = {
      expr =
        let
          c = fixture "wallet";
        in
        {
          enabled = enabled c;
          failing = failing c;
          backup = c.services.tender-stack.vss-server.regtest.backup.directory;
        };
      expected = {
        enabled = [
          "bitcoind.regtest"
          "esplora.regtest"
          "vss-server.regtest"
        ];
        failing = [ ];
        backup = "/mnt/backup/vss-regtest-postgresql";
      };
    };

    testFullFixture = {
      expr =
        let
          c = fixture "full";
          node = c.services.tender-stack.ldk-server.regtest;
        in
        {
          enabled = enabled c;
          failing = failing c;
          backup = c.services.tender-stack.vss-server.regtest.backup.directory;
          inherit (node) rgsServerUrl;
          terms = {
            inherit (node.lsps2)
              enable
              advertiseService
              openingFeePpm
              minOpeningFeeMsat
              minPaymentSizeMsat
              maxPaymentSizeMsat
              overProvisioningPpm
              ;
          };
        };
      expected = {
        enabled = [
          "bitcoind.regtest"
          "esplora.regtest"
          "ldk-server.regtest"
          "vss-server.regtest"
        ];
        failing = [ ];
        backup = "/mnt/backup/vss-regtest-postgresql";
        rgsServerUrl = null;
        terms = {
          enable = true;
          advertiseService = false;
          openingFeePpm = 10000;
          minOpeningFeeMsat = 0;
          minPaymentSizeMsat = 1010102;
          maxPaymentSizeMsat = 250000000;
          overProvisioningPpm = 1000000;
        };
      };
    };

    testServiceKeys = {
      expr =
        let
          c = evalToml (
            full "regtest"
            + ''
              advertise_service = true
              min_channel_lifetime = 100
              max_client_to_self_delay = 200
              client_trusts_lsp = false
              disable_client_reserve = false
              existing_client_buys = "open"
              inbound_splice_min_depth = 3
              [bitcoind]
              txindex = true
              db_cache = 512
              [bitcoind.p2p]
              listen = true
              port = 12345
              bind = ["127.0.0.2"]
              [node]
              alias = "full"
              announcement_addresses = ["203.0.113.10:9735"]
              bind_address = "127.0.0.3"
              log_level = "Debug"
              [wallet_backend.fulcrum]
              enable = true
              [wallet_backend.rgs]
              enable = true
              ${peers}
            ''
          ) { };
          btc = c.services.tender-stack.bitcoind.regtest;
          node = c.services.tender-stack.ldk-server.regtest;
        in
        {
          failing = failing c;
          bitcoind = {
            inherit (btc) txindex dbCache;
            inherit (btc.p2p) listen port bind;
          };
          node = {
            inherit (node)
              alias
              announcementAddresses
              bindAddress
              logLevel
              ;
          };
          lsps2 = {
            inherit (node.lsps2)
              advertiseService
              minChannelLifetime
              maxClientToSelfDelay
              clientTrustsLsp
              disableClientReserve
              existingClientBuys
              inboundSpliceMinDepth
              ;
          };
          fulcrum = c.services.tender-stack.fulcrum.regtest.enable;
          rgs = {
            inherit (c.services.tender-stack.rgs.regtest) enable peers;
          };
        };
      expected = {
        failing = [ ];
        bitcoind = {
          txindex = true;
          dbCache = 512;
          listen = true;
          port = 12345;
          bind = [ "127.0.0.2" ];
        };
        node = {
          alias = "full";
          announcementAddresses = [ "203.0.113.10:9735" ];
          bindAddress = "127.0.0.3";
          logLevel = "Debug";
        };
        lsps2 = {
          advertiseService = true;
          minChannelLifetime = 100;
          maxClientToSelfDelay = 200;
          clientTrustsLsp = false;
          disableClientReserve = false;
          existingClientBuys = "open";
          inboundSpliceMinDepth = 3;
        };
        fulcrum = true;
        rgs = {
          enable = true;
          peers = [ peer ];
        };
      };
    };

    testWalletRouting = {
      expr =
        let
          c = evalToml (
            wallet "regtest"
            + "[host]\nhardened = false\n[wallet_backend.fulcrum]\nenable = true\n"
            + "[wallet_backend.rgs]\nenable = true\n"
            + peers
          ) { };
        in
        {
          failing = failing c;
          hardened = c.services.tender-stack.profiles.hardenedHost.enable;
          fulcrum = c.services.tender-stack.fulcrum.regtest.enable;
          rgs = {
            inherit (c.services.tender-stack.rgs.regtest) enable peers;
          };
        };
      expected = {
        failing = [ ];
        hardened = false;
        fulcrum = true;
        rgs = {
          enable = true;
          peers = [ peer ];
        };
      };
    };

    testExposedListeners = {
      expr =
        let
          c = evalToml (
            head "private-node" "regtest"
            + ''
              [bitcoind.p2p]
              listen = true
              firewall_interfaces = ["eth0"]
              [node]
              bind_address = "0.0.0.0"
              firewall_interfaces = ["eth1"]
            ''
          ) { };
        in
        {
          failing = failing c;
          bitcoind = c.services.tender-stack.bitcoind.regtest.p2p.firewall.interfaces;
          node = c.services.tender-stack.ldk-server.regtest.firewall.interfaces;
        };
      expected = {
        failing = [ ];
        bitcoind = [ "eth0" ];
        node = [ "eth1" ];
      };
    };

    testUnset = {
      expr =
        let
          c = evalFile null { };
        in
        {
          enabled = enabled c;
          failing = failing c;
          inherit (c.networking) hostName;
          hardened = c.services.tender-stack.profiles.hardenedHost.enable;
          proxy = c.services.tender-stack.proxy.enable;
          status = c.services.tender-stack.status.enable;
        };
      expected = {
        enabled = [ ];
        failing = [ ];
        hostName = "nixos";
        hardened = false;
        proxy = false;
        status = false;
      };
    };

    testBootstrapManifest = {
      expr =
        let
          c = evalToml (
            full "regtest"
            + ''
              [node]
              alias = "full"
            ''
            + peerTable ""
          ) { };
        in
        {
          failing = failing c;
          manifest = manifestOf c;
          registered = lib.elem "/var/lib/tender-stack-bootstrap/regtest" c.services.tender-stack.internal.stateDirectories;
        };
      expected = {
        failing = [ ];
        registered = true;
        manifest = {
          anchor_reserve_per_channel_sats = 25000;
          profile = "full-lsp";
          network = "regtest";
          alias = "full";
          lsps2 = {
            advertise_service = false;
            opening_fee_ppm = 10000;
            min_opening_fee_msat = 0;
            min_payment_size_msat = 1010102;
            max_payment_size_msat = 250000000;
            over_provisioning_ppm = 1000000;
          };
          peers = [
            {
              uri = peer;
              capacity_sats = 100000;
              announce = true;
              min_channel_sats = null;
            }
          ];
          state_dir = "/var/lib/tender-stack-bootstrap/regtest";
          tools = {
            tender_stack = "/run/current-system/sw/bin/tender-stack";
            bitcoin_cli = "/run/current-system/sw/bin/bitcoin-cli-regtest";
            ldk_server_cli = "/run/current-system/sw/bin/ldk-server-cli-regtest";
            ldk_server_export_seed = "/run/current-system/sw/bin/ldk-server-export-seed-regtest";
          };
        };
      };
    };

    # A host's definition wins over the file, for the manifest as for the node.
    testBootstrapFollowsHost = {
      expr =
        let
          c =
            evalToml
              (
                full "regtest"
                + ''
                  [node]
                  alias = "full"
                ''
                + peerTable ""
              )
              {
                services.tender-stack.ldk-server.regtest = {
                  alias = lib.mkForce null;
                  lsps2.openingFeePpm = 20000;
                };
              };
          inherit (manifestOf c) alias lsps2 peers;
        in
        {
          inherit alias;
          fee = lsps2.opening_fee_ppm;
          announce = map (p: p.announce) peers;
        };
      expected = {
        alias = null;
        fee = 20000;
        announce = [ false ];
      };
    };

    testBootstrapWallet = {
      expr =
        let
          inherit (manifestOf (fixture "wallet")) lsps2 peers tools;
        in
        {
          inherit lsps2 peers;
          inherit (tools) ldk_server_cli ldk_server_export_seed;
        };
      expected = {
        lsps2 = null;
        peers = [ ];
        ldk_server_cli = null;
        ldk_server_export_seed = null;
      };
    };

    # The status and deployment modules both install it.
    testOneTenderStackInSystemPackages = {
      expr = lib.length (lib.unique (map (p: p.drvPath) (cliPackages (fixture "full"))));
      expected = 1;
    };

    testBootstrapUnsetFile = {
      expr = (evalFile null { }).environment.etc ? "tender-stack/bootstrap.json";
      expected = false;
    };

    testBootstrapNeedsStatus = {
      expr = failing (
        evalToml (head "private-node" "regtest") {
          services.tender-stack.status.enable = lib.mkForce false;
        }
      );
      expected = [
        "tender-stack.toml: tender-stack bootstrap reads tender-stack status: set services.tender-stack.status.enable = true."
      ];
    };

    testBootstrapAnnounceNeedsAlias = {
      expr = failing (
        evalToml (
          full "regtest"
          + ''
            [node]
            alias = "full"
          ''
          + peerTable "announce = true"
        ) { services.tender-stack.ldk-server.regtest.alias = lib.mkForce null; }
      );
      expected = [
        "tender-stack.toml: [[peers]] ${peer} has announce = true, but the node has no alias: set services.tender-stack.ldk-server.regtest.alias, or remove announce."
      ];
    };

    testInitAccepted = {
      expr = byName (s: initFacts (evalFile s.fixture { })) scenarios.accepted;
      expected = byName (s: { metrics = null; } // s.expected // { failing = [ ]; }) scenarios.accepted;
    };

    testInitRefused = {
      expr = byName (c: failing (evalToml c.toml { })) ruleRefused;
      expected = byName (c: c.nixMessages) ruleRefused;
    };

    testInitTypeRefused = {
      expr = byName (c: {
        accepted = accepts c.toml;
        twin = failing (evalToml c.passingTwin { });
      }) typeRefused;
      expected = byName (_: {
        accepted = false;
        twin = [ ];
      }) typeRefused;
    };

    testInitStricter = {
      expr = byName (c: failing (evalToml c.toml { })) scenarios.cliStricter;
      expected = byName (_: [ ]) scenarios.cliStricter;
    };

    testProblems = {
      expr = lib.mapAttrs (_: case: failing (evalToml (lib.head case) { })) refused;
      expected = lib.mapAttrs (_: lib.last) refused;
    };

    testClientTrustsWithBesideChannels = {
      expr = lib.genAttrs [ "open" "splice_or_open" ] (buys: failing (evalToml (clientTrusts buys) { }));
      expected = {
        open = [ ];
        splice_or_open = [ ];
      };
    };

    testStrict = {
      expr = lib.mapAttrs (_: map accepts) strict;
      expected = lib.mapAttrs (_: _: [
        false
        true
      ]) strict;
    };

    testOtherNetworks = {
      expr = {
        mainnet = failing (evalToml (wallet "mainnet" + posix + encryption) { });
        mainnetNoBackup = failing (evalToml (wallet "mainnet") { });
        mainnetAckNoBackup = failing (
          evalToml (wallet "mainnet" + "[backup]\nacknowledge_no_backup = true\n") { }
        );
        mainnetAckConflictS3 = failing (
          evalToml (
            wallet "mainnet" + "[backup]\ntype = \"s3\"\nacknowledge_no_backup = true\n" + encryption + s3Table
          ) { }
        );
        mainnetAckConflictDirectory = failing (
          evalToml (
            wallet "mainnet" + "[backup]\nacknowledge_no_backup = true\ndirectory = \"/mnt/backup\"\n"
          ) { }
        );
        mainnetAckConflictEncryption = failing (
          evalToml (wallet "mainnet" + "[backup]\nacknowledge_no_backup = true\n" + encryption) { }
        );
        testnet4 = failing (evalToml (wallet "testnet4" + posix + encryption) { });
        disabledProxy = failing (
          evalToml (wallet "testnet4" + "[proxy]\nenable = false\n" + vhost "rgs") { }
        );
      };
      expected =
        let
          ackConflict = [
            "tender-stack.toml: backup.acknowledge_no_backup = true cannot be combined with backup.type = \"s3\", backup.directory, [backup.s3], or backup.encryption (leaving it set would silence the mainnet backup guard if backups are later disabled): remove acknowledge_no_backup to keep backups enabled, or remove the backup keys only for a disposable setup."
          ];
        in
        {
          mainnet = [ ];
          mainnetNoBackup = [
            "tender-stack.toml: network = \"mainnet\" with profile = \"wallet-backend\" requires [backup] in tender-stack.toml because losing a mainnet VSS database loses every client's encrypted Lightning state: configure [backup] with directory (or type = \"s3\"), or set [backup] acknowledge_no_backup = true only for disposable test setups."
          ];
          mainnetAckNoBackup = [ ];
          mainnetAckConflictS3 = ackConflict;
          mainnetAckConflictDirectory = ackConflict;
          mainnetAckConflictEncryption = ackConflict;
          testnet4 = [ ];
          disabledProxy = [ ];
        };
    };

    testRequireTokenFile = {
      expr =
        let
          c = evalToml (full "mutinynet" + "require_token_file = \"/run/secrets/lsps2-token\"\n") { };
        in
        {
          failing = failing c;
          requireTokenFile = c.services.tender-stack.ldk-server.mutinynet.lsps2.requireTokenFile;
          storePathAccepted = accepts (
            full "mutinynet" + "require_token_file = \"/nix/store/00000000000000000000000000000000-tok\"\n"
          );
          percentAccepted = accepts (full "mutinynet" + "require_token_file = \"/run/secrets/%n-tok\"\n");
        };
      expected = {
        failing = [ ];
        requireTokenFile = "/run/secrets/lsps2-token";
        storePathAccepted = false;
        percentAccepted = false;
      };
    };

    testEncryptedPosix = {
      expr =
        let
          c = evalToml (full "mutinynet" + posix + encryption) { };
        in
        {
          failing = failing c;
          backup = backupFacts c "mutinynet";
        };
      expected = {
        failing = [ ];
        backup = lib.genAttrs [ "vss-server" "rgs" ] (service: {
          enable = true;
          type = "posix";
          directory = "/mnt/backup/${if service == "rgs" then "rgs" else "vss"}-mutinynet-postgresql";
          passphraseFile = "/run/secrets/pass";
          encrypted = true;
          path = null;
        });
      };
    };

    testS3 = {
      expr =
        let
          c = evalToml (full "mutinynet" + s3 + "uri_style = \"path\"\n") {
            services.tender-stack.vss-server.mutinynet.backup.s3.region = "eu-west-1";
          };
          vss = c.services.tender-stack.vss-server.mutinynet.backup.s3;
        in
        {
          failing = failing c;
          backup = backupFacts c "mutinynet";
          timers = map (cluster: c.systemd.timers ? "${cluster}-backup") [
            "vss-mutinynet-postgresql"
            "rgs-mutinynet-postgresql"
          ];
          overridden = {
            inherit (vss)
              region
              bucket
              endpoint
              keyFile
              secretKeyFile
              uriStyle
              ;
          };
        };
      expected = {
        failing = [ ];
        backup = lib.genAttrs [ "vss-server" "rgs" ] (service: {
          enable = true;
          type = "s3";
          directory = null;
          passphraseFile = "/run/secrets/pass";
          encrypted = true;
          path = "/node-a/${if service == "rgs" then "rgs" else "vss"}-mutinynet-postgresql";
        });
        timers = [
          true
          true
        ];
        overridden = {
          region = "eu-west-1";
          bucket = "lsp-backups";
          endpoint = "s3.example.test";
          keyFile = "/run/secrets/key";
          secretKeyFile = "/run/secrets/secret";
          uriStyle = "path";
        };
      };
    };

    testProxy = {
      expr =
        let
          file = extra: wallet "regtest" + proxy + vhost "vss" + extra;
          c = evalToml (file "") { };
          custom = evalToml (file "max_request_body_size = 1048576\n") { };
        in
        {
          failing = failing c;
          default = c.services.tender-stack.vss-server.regtest.maxRequestBodySize;
          custom = custom.services.tender-stack.vss-server.regtest.maxRequestBodySize;
          inherit (c.services.tender-stack.proxy.vss.regtest) enable domain;
          rgsOff = failing (evalToml (wallet "regtest" + proxy + vhost "rgs") { });
        };
      expected = {
        failing = [ ];
        default = 16777216;
        custom = 1048576;
        enable = true;
        domain = "vss.example.test";
        rgsOff = [
          "services.tender-stack.proxy.rgs.regtest requires its backend service to be enabled: set services.tender-stack.rgs.regtest.enable = true."
        ];
      };
    };

    testProxyAcme = {
      expr =
        let
          c = evalToml (
            wallet "regtest"
            + "[wallet_backend.rgs]\nenable = true\n"
            + peers
            + ''
              [proxy]
              bind_addresses = ["0.0.0.0"]
              firewall_interfaces = ["eth0"]
              http_redirect = true
              [proxy.acme]
              accept_terms = true
              email = "ops@example.test"
              dns_provider = "cloudflare"
              environment_file = "/run/secrets/acme-env"
              [proxy.esplora]
              domain = "esplora.example.test"
              [proxy.rgs]
              domain = "rgs.example.test"
            ''
          ) { };
          inherit (c.services.tender-stack) proxy;
        in
        {
          failing = failing c;
          inherit (proxy) enable bindAddresses httpRedirect;
          interfaces = proxy.firewall.interfaces;
          acme = {
            inherit (proxy.acme)
              enable
              acceptTerms
              email
              dnsProvider
              environmentFile
              ;
          };
          esplora = {
            inherit (proxy.esplora.regtest) enable domain;
          };
          rgs = {
            inherit (proxy.rgs.regtest) enable domain;
          };
        };
      expected = {
        failing = [ ];
        enable = true;
        bindAddresses = [ "0.0.0.0" ];
        httpRedirect = true;
        interfaces = [ "eth0" ];
        acme = {
          enable = true;
          acceptTerms = true;
          email = "ops@example.test";
          dnsProvider = "cloudflare";
          environmentFile = "/run/secrets/acme-env";
        };
        esplora = {
          enable = true;
          domain = "esplora.example.test";
        };
        rgs = {
          enable = true;
          domain = "rgs.example.test";
        };
      };
    };

    testProxyCertificates = {
      expr =
        let
          c = evalToml (
            wallet "regtest"
            + "[wallet_backend.rgs]\nenable = true\n"
            + peers
            + proxy
            + lib.concatMapStrings vhost [
              "vss"
              "esplora"
              "rgs"
            ]
          ) { };
        in
        {
          failing = failing c;
          certificates = lib.genAttrs [ "vss" "esplora" "rgs" ] (kind: {
            inherit (c.services.tender-stack.proxy.${kind}.regtest) sslCertificate sslCertificateKey;
          });
        };
      expected = {
        failing = [ ];
        certificates = lib.genAttrs [ "vss" "esplora" "rgs" ] (kind: {
          sslCertificate = "/etc/ssl/certs/${kind}.crt";
          sslCertificateKey = "/run/secrets/${kind}.key";
        });
      };
    };

    testLsps2OffLeavesNoTerms = {
      expr = failing (
        evalToml (
          full "regtest"
          + ''
            min_channel_lifetime = 100
            client_trusts_lsp = false
            existing_client_buys = "open"
            inbound_splice_min_depth = 3
          ''
        ) { services.tender-stack.ldk-server.regtest.lsps2.enable = false; }
      );
      expected = [ ];
    };

    testMetricsPullOnly = {
      expr =
        let
          c = evalToml (head "private-node" "regtest" + "[metrics]\n") { };
        in
        {
          failing = failing c;
          metrics = metricsFacts c;
          units = map (name: c.systemd.services ? ${name}) [
            "tender-stack-node-exporter"
            "tender-stack-vmagent"
          ];
        };
      expected = {
        failing = [ ];
        metrics = {
          port = 9100;
          vmagent = false;
          url = null;
          bearerTokenFile = null;
          scrapeInterval = "60s";
          maxDiskUsagePerUrl = "100MB";
          externalLabels = { };
        };
        units = [
          true
          false
        ];
      };
    };

    testMetricsRemoteWrite = {
      expr =
        let
          c = evalToml (
            wallet "regtest"
            + ''
              [metrics]
              remote_write_url = "https://metrics.example.test/api/v1/write"
            ''
          ) { services.tender-stack.metrics.vmagent.scrapeInterval = "15s"; };
        in
        {
          failing = failing c;
          metrics = metricsFacts c;
          units = map (name: c.systemd.services ? ${name}) [
            "tender-stack-node-exporter"
            "tender-stack-vmagent"
          ];
        };
      expected = {
        failing = [ ];
        metrics = {
          port = 9100;
          vmagent = true;
          url = "https://metrics.example.test/api/v1/write";
          bearerTokenFile = null;
          scrapeInterval = "15s";
          maxDiskUsagePerUrl = "100MB";
          externalLabels = { };
        };
        units = [
          true
          true
        ];
      };
    };

    testHostname = {
      expr =
        let
          toml = wallet "regtest" + "[host]\nhostname = \"node-a\"\n";
        in
        {
          overDefault = (evalToml toml { networking.hostName = lib.mkDefault ""; }).networking.hostName;
          underHost = (evalToml toml { networking.hostName = "host-wins"; }).networking.hostName;
        };
      expected = {
        overDefault = "node-a";
        underHost = "host-wins";
      };
    };

    testUtxoPoolTable = {
      expr =
        let
          enabledCfg = evalToml (
            full "regtest"
            + ''
              [utxo_pool]
              min_utxo_count = 3
              target_utxo_count = 8
              target_utxo_sats = 500000
              max_fee_rate_sat_per_vb = 25
              max_total_fee_sats = 40000
              max_daily_fee_sats = 200000
              allow_split_last_confirmed_coin = true
              interval = "10m"
              dry_run = true
            ''
          ) { };
          disabledCfg = evalToml (full "regtest" + "[utxo_pool]\nenable = false\n") { };
        in
        {
          enabledFailing = failing enabledCfg;
          disabledFailing = failing disabledCfg;
          disabledEnable = disabledCfg.services.tender-stack.ldk-server.regtest.utxoPool.enable;
          pool = enabledCfg.services.tender-stack.ldk-server.regtest.utxoPool;
          timerPresent = enabledCfg.systemd.timers ? tender-stack-utxo-pool-regtest;
        };
      expected = {
        enabledFailing = [ ];
        disabledFailing = [ ];
        disabledEnable = false;
        pool = {
          enable = true;
          minUtxoCount = 3;
          targetUtxoCount = 8;
          targetUtxoSats = 500000;
          maxFeeRateSatPerVb = 25;
          maxTotalFeeSats = 40000;
          maxDailyFeeSats = 200000;
          allowSplitLastConfirmedCoin = true;
          interval = "10m";
          dryRun = true;
        };
        timerPresent = true;
      };
    };

    testRgsPruningTable = {
      expr =
        let
          pk1 = "02${lib.fixedWidthString 64 "a" ""}";
          unboundedChannels = evalToml (
            wallet "mainnet" + posix + "[wallet_backend.rgs.pruning]\nmax_channels = 0\n"
          ) { };
          unboundedNodes = evalToml (
            wallet "mainnet" + posix + "[wallet_backend.rgs.pruning]\nmax_nodes = 0\n"
          ) { };
          disabledWithPins = evalToml (
            wallet "mainnet"
            + posix
            + ''
              [wallet_backend.rgs.pruning]
              enable = false
              pinned_nodes = ["${pk1}"]
            ''
          ) { };
          customRegtest = evalToml (
            wallet "regtest"
            + "[wallet_backend.rgs]\nenable = true\n"
            + peers
            + ''
              [wallet_backend.rgs.pruning]
              enable = true
              max_channels = 500
              max_nodes = 200
              min_capacity_sats = 50000
              pinned_nodes = ["${pk1}"]
              hysteresis_bps = 1500
              disable_grace_secs = 3600
            ''
          ) { };
          hostOverrides = evalToml (
            wallet "mainnet" + posix + "[wallet_backend.rgs.pruning]\nmax_channels = 0\n"
          ) { services.tender-stack.rgs.mainnet.pruning.maxChannels = 12000; };
        in
        {
          unboundedChannelsFailing = failing unboundedChannels;
          unboundedChannelsVal = unboundedChannels.services.tender-stack.rgs.mainnet.pruning.maxChannels;
          unboundedChannelsKeepsMaxNodes =
            unboundedChannels.services.tender-stack.rgs.mainnet.pruning.maxNodes;
          unboundedNodesFailing = failing unboundedNodes;
          unboundedNodesVal = unboundedNodes.services.tender-stack.rgs.mainnet.pruning.maxNodes;
          unboundedNodesKeepsMaxChannels =
            unboundedNodes.services.tender-stack.rgs.mainnet.pruning.maxChannels;
          disabledFailing = failing disabledWithPins;
          disabledEnable = disabledWithPins.services.tender-stack.rgs.mainnet.pruning.enable;
          disabledEnvEmpty =
            lib.filterAttrs (
              k: _: lib.hasPrefix "RAPID_GOSSIP_SYNC_SERVER_PRUNE_" k
            ) disabledWithPins.systemd.services.rgs-mainnet.environment == { };
          customFailing = failing customRegtest;
          customPruning = customRegtest.services.tender-stack.rgs.regtest.pruning;
          hostOverrideVal = hostOverrides.services.tender-stack.rgs.mainnet.pruning.maxChannels;
        };
      expected =
        let
          pk1 = "02${lib.fixedWidthString 64 "a" ""}";
        in
        {
          unboundedChannelsFailing = [ ];
          unboundedChannelsVal = null;
          unboundedChannelsKeepsMaxNodes = 6500;
          unboundedNodesFailing = [ ];
          unboundedNodesVal = null;
          unboundedNodesKeepsMaxChannels = 26000;
          disabledFailing = [ ];
          disabledEnable = false;
          disabledEnvEmpty = true;
          customFailing = [ ];
          customPruning = {
            enable = true;
            maxChannels = 500;
            maxNodes = 200;
            minCapacitySats = 50000;
            pinnedNodes = [ pk1 ];
            hysteresisBps = 1500;
            disableGraceSecs = 3600;
            checkUtxoSpentness = false;
            utxoRecheckSecs = 21600;
            utxoExclusionDelayBlocks = 72;
            utxoMaxNewAbsentPct = 5;
          };
          hostOverrideVal = 12000;
        };
    };

    testRgsUtxoSpentnessTable = {
      expr =
        let
          enabledCfg = evalToml (
            wallet "mutinynet"
            + ''
              [wallet_backend.rgs.pruning]
              check_utxo_spentness = true
              utxo_recheck_secs = 0
              utxo_exclusion_delay_blocks = 2
              utxo_max_new_absent_pct = 100
            ''
          ) { };
          hostOverride = evalToml (
            wallet "mutinynet"
            + ''
              [wallet_backend.rgs.pruning]
              check_utxo_spentness = true
            ''
          ) { services.tender-stack.rgs.mutinynet.pruning.checkUtxoSpentness = false; };
          pruningOff = evalToml (
            wallet "mutinynet"
            + ''
              [wallet_backend.rgs.pruning]
              enable = false
              check_utxo_spentness = true
            ''
          ) { };
        in
        {
          enabledFailing = failing enabledCfg;
          inherit (enabledCfg.services.tender-stack.rgs.mutinynet.pruning)
            checkUtxoSpentness
            utxoRecheckSecs
            utxoExclusionDelayBlocks
            utxoMaxNewAbsentPct
            ;
          env = lib.filterAttrs (
            k: _:
            builtins.elem k [
              "RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS"
              "RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS"
              "RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS"
              "RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT"
            ]
          ) enabledCfg.systemd.services.rgs-mutinynet.environment;
          hostOverrideVal = hostOverride.services.tender-stack.rgs.mutinynet.pruning.checkUtxoSpentness;
          pruningOffFailing = failing pruningOff;
          pruningOffEnv = lib.filterAttrs (
            k: _:
            builtins.elem k [
              "RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS"
              "RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS"
              "RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS"
              "RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT"
            ]
          ) pruningOff.systemd.services.rgs-mutinynet.environment;
          regtestOmittedEnableFailing = failing (
            evalToml (
              wallet "regtest"
              + "[wallet_backend.rgs]\nenable = true\n"
              + peers
              + "[wallet_backend.rgs.pruning]\ncheck_utxo_spentness = true\n"
            ) { }
          );
          testnet4Failing = failing (
            evalToml (wallet "testnet4" + "[wallet_backend.rgs.pruning]\ncheck_utxo_spentness = true\n") { }
          );
          rgsOffFailing = failing (
            evalToml (
              wallet "mutinynet"
              + "[wallet_backend.rgs]\nenable = false\n[wallet_backend.rgs.pruning]\ncheck_utxo_spentness = true\n"
            ) { }
          );
          invalidTypes =
            map (line: accepts (wallet "mutinynet" + "[wallet_backend.rgs.pruning]\n${line}\n"))
              [
                "check_utxo_spentness = \"true\""
                "utxo_recheck_secs = -1"
                "utxo_exclusion_delay_blocks = 0"
                "utxo_max_new_absent_pct = 0"
                "utxo_max_new_absent_pct = 101"
              ];
        };
      expected = {
        enabledFailing = [ ];
        checkUtxoSpentness = true;
        utxoRecheckSecs = 0;
        utxoExclusionDelayBlocks = 2;
        utxoMaxNewAbsentPct = 100;
        env = {
          RAPID_GOSSIP_SYNC_SERVER_PRUNE_CHECK_UTXO_SPENTNESS = "true";
          RAPID_GOSSIP_SYNC_SERVER_UTXO_RECHECK_SECS = "0";
          RAPID_GOSSIP_SYNC_SERVER_UTXO_EXCLUSION_DELAY_BLOCKS = "2";
          RAPID_GOSSIP_SYNC_SERVER_UTXO_MAX_NEW_ABSENT_PCT = "100";
        };
        hostOverrideVal = false;
        pruningOffFailing = [ ];
        pruningOffEnv = { };
        regtestOmittedEnableFailing = [
          "tender-stack.toml: wallet_backend.rgs.pruning options are set on regtest, where pruning defaults off: set wallet_backend.rgs.pruning.enable = true to activate them, set enable = false explicitly, or remove [wallet_backend.rgs.pruning]."
        ];
        testnet4Failing = [ (testnet4Rgs "[wallet_backend.rgs.pruning]") ];
        rgsOffFailing = [
          "tender-stack.toml: [wallet_backend.rgs.pruning] is set while RGS is off: set wallet_backend.rgs.enable = true, or remove [wallet_backend.rgs.pruning]."
        ];
        invalidTypes = [
          false
          false
          false
          false
          false
        ];
      };
    };

    testRgsSnapshotInterval = {
      expr =
        let
          defaultCfg = evalToml (wallet "mainnet" + posix) { };
          hourlyCfg = evalToml (wallet "mutinynet" + "[wallet_backend.rgs]\nsnapshot_interval = 3600\n") { };
          overrideCfg = evalToml (wallet "mutinynet" + "[wallet_backend.rgs]\nsnapshot_interval = 3600\n") {
            services.tender-stack.rgs.mutinynet.snapshotInterval = 10800;
          };
        in
        {
          defaultFailing = failing defaultCfg;
          defaultInterval = defaultCfg.services.tender-stack.rgs.mainnet.snapshotInterval;
          defaultMaxAge = defaultCfg.services.tender-stack.rgs.mainnet.freshnessCheck.maxAge;
          hourlyFailing = failing hourlyCfg;
          hourlyInterval = hourlyCfg.services.tender-stack.rgs.mutinynet.snapshotInterval;
          hourlyMaxAge = hourlyCfg.services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge;
          hourlyIntervalEnv =
            hourlyCfg.systemd.services.rgs-mutinynet.environment.RAPID_GOSSIP_SYNC_SERVER_SNAPSHOT_INTERVAL;
          hourlyGranularityEnv =
            hourlyCfg.systemd.services.rgs-mutinynet.environment.RAPID_GOSSIP_SYNC_SERVER_SYMLINK_GRANULARITY_INTERVAL;
          overrideInterval = overrideCfg.services.tender-stack.rgs.mutinynet.snapshotInterval;
          overrideMaxAge = overrideCfg.services.tender-stack.rgs.mutinynet.freshnessCheck.maxAge;
          invalidValues =
            map (v: accepts (wallet "mutinynet" + "[wallet_backend.rgs]\nsnapshot_interval = ${v}\n"))
              [
                "1800"
                "5400"
                "172800"
                "\"3600\""
              ];
        };
      expected = {
        defaultFailing = [ ];
        defaultInterval = 10800;
        defaultMaxAge = 14400;
        hourlyFailing = [ ];
        hourlyInterval = 3600;
        hourlyMaxAge = 7200;
        hourlyIntervalEnv = "3600";
        hourlyGranularityEnv = "3600";
        overrideInterval = 10800;
        overrideMaxAge = 14400;
        invalidValues = [
          false
          false
          false
          false
        ];
      };
    };
  };
in
pkgs.runCommand "deployment-assertions" { } (
  if wrong == [ ] then
    # No lsp exists under /run/current-system here, so reaching it shows the manifest was read.
    lib.concatMapStrings (c: ''
      status=0
      ${lib.getExe (lib.head (cliPackages c))} bootstrap --json --manifest ${manifestFile c} \
        --state-dir "$TMPDIR/state" > out || status=$?
      cat out
      [ "$status" -eq 1 ]
      grep -q '"code":"command_failed","message":"tender-stack status failed: cannot run:' out
    '') manifests
    + "touch $out"
  else
    "echo ${lib.escapeShellArg (builtins.toJSON wrong)} >&2; exit 1"
)
