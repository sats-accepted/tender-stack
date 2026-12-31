# Spec: specs/deployment-and-bootstrap.md: the tender-stack init command lines that checks.init-roundtrip runs and deployment-assertions evaluates.
let
  accept = name: args: expected: {
    inherit name args expected;
    fixture = ./fixtures + "/init-${name}.toml";
  };

  head = profile: network: ''
    schema_version = 1
    profile = "${profile}"
    network = "${network}"
  '';
  flags = profile: network: [
    "--profile"
    profile
    "--network"
    network
  ];
  preset = [
    "--lsps2-preset"
    "default"
  ];
  lsps2 = ''
    [lsps2]
    opening_fee_ppm = 10000
    min_opening_fee_msat = 0
    min_payment_size_msat = 1010102
    max_payment_size_msat = 250000000
    over_provisioning_ppm = 1000000
  '';

  posix = directory: ''
    [backup]
    directory = "${directory}"
  '';
  passphrase = file: ''
    [backup.encryption]
    enable = true
    passphrase_file = "${file}"
  '';
  encryptedPosix = file: posix "/mnt/backup" + passphrase file;
  encryptedPosixFlags = file: [
    "--backup-posix"
    "/mnt/backup"
    "--backup-passphrase-file"
    file
  ];

  storeSecret = "/nix/store/00000000000000000000000000000000-x";
  unhashedStoreSecret = "/nix/store/foo";
  nodeId = "02${builtins.concatStringsSep "" (builtins.genList (_: "aa") 32)}";
  peerUri = "${nodeId}@203.0.113.10:9735";
  peerTable = keys: ''
    [[peers]]
    uri = "${peerUri}"
    ${keys}
  '';
  remoteWriteUrl = "https://metrics.example.test/api/v1/write";
  metricsTable = keys: ''
    [metrics]
    ${keys}
  '';
  pushTable =
    keys:
    metricsTable ''
      remote_write_url = "${remoteWriteUrl}"
      ${keys}
    '';
  pushFlags = [
    "--metrics-remote-write-url"
    remoteWriteUrl
  ];
  # A value tender-stack.toml's types refuse, beside a file that differs only in it.
  badMetric = name: args: cliError: toml: twin: {
    inherit name cliError;
    args = flags "private-node" "regtest" ++ args;
    toml = head "private-node" "regtest" + toml;
    nixMessages = null;
    passingTwin = head "private-node" "regtest" + twin;
  };
  needsUrl = name: key: args: toml: {
    inherit name;
    args = flags "private-node" "regtest" ++ args;
    cliError = "metrics.${key} requires metrics.remote_write_url";
    toml = head "private-node" "regtest" + toml;
    nixMessages = [
      "tender-stack.toml: metrics.${key} requires metrics.remote_write_url: set it, or remove ${key}."
    ];
  };
  badPortPeer = "02${builtins.concatStringsSep "" (builtins.genList (_: "00") 32)}@127.0.0.1:65536";
in
{
  accepted = [
    (accept "private" (flags "private-node" "regtest") {
      enabled = [
        "bitcoind.regtest"
        "ldk-server.regtest"
      ];
      alias = null;
      backup = null;
      proxy = null;
    })

    (accept "routing"
      (
        flags "routing-node" "signet"
        ++ [
          "--alias"
          "routing"
          "--announcement-address"
          "203.0.113.10:9735"
          "--node-bind"
          "0.0.0.0"
          "--node-firewall-interface"
          "eth0"
        ]
      )
      {
        enabled = [
          "bitcoind.signet"
          "ldk-server.signet"
        ];
        alias = "routing";
        backup = null;
        proxy = null;
      }
    )

    (accept "wallet-posix"
      (
        flags "wallet-backend" "mainnet"
        ++ [ "--fulcrum" ]
        ++ encryptedPosixFlags "/run/secrets/backup-passphrase"
      )
      {
        enabled = [
          "bitcoind.mainnet"
          "esplora.mainnet"
          "fulcrum.mainnet"
          "rgs.mainnet"
          "vss-server.mainnet"
        ];
        alias = null;
        backup = {
          type = "posix";
          directory = "/mnt/backup/vss-mainnet-postgresql";
          path = null;
          encrypted = true;
        };
        proxy = null;
      }
    )

    (accept "wallet-s3-acme"
      (
        flags "wallet-backend" "mutinynet"
        ++ [
          "--backup-s3-bucket"
          "lsp-backups"
          "--backup-s3-endpoint"
          "s3.example.test"
          "--backup-s3-region"
          "us-east-1"
          "--backup-s3-key-file"
          "/run/secrets/s3-key"
          "--backup-s3-secret-key-file"
          "/run/secrets/s3-secret-key"
          "--backup-s3-path-prefix"
          "/node-a"
          "--backup-passphrase-file"
          "/run/secrets/backup-passphrase"
          "--proxy-bind"
          "0.0.0.0"
          "--proxy-firewall-interface"
          "eth0"
          "--proxy-acme-email"
          "ops@example.test"
          "--proxy-acme-accept-terms"
          "--proxy-vss-domain"
          "vss.example.test"
          "--proxy-esplora-domain"
          "esplora.example.test"
          "--proxy-rgs-domain"
          "rgs.example.test"
        ]
      )
      {
        enabled = [
          "bitcoind.mutinynet"
          "esplora.mutinynet"
          "rgs.mutinynet"
          "vss-server.mutinynet"
        ];
        alias = null;
        backup = {
          type = "s3";
          directory = null;
          path = "/node-a/vss-mutinynet-postgresql";
          encrypted = true;
        };
        proxy = {
          acme = true;
          domains = {
            esplora = "esplora.example.test";
            rgs = "rgs.example.test";
            vss = "vss.example.test";
          };
        };
      }
    )

    (accept "full-lsp" (flags "full-lsp" "mutinynet" ++ preset) {
      enabled = [
        "bitcoind.mutinynet"
        "esplora.mutinynet"
        "ldk-server.mutinynet"
        "rgs.mutinynet"
        "vss-server.mutinynet"
      ];
      alias = null;
      backup = null;
      proxy = null;
    })

    (accept "full-manual-proxy"
      (
        flags "full-lsp" "regtest"
        ++ [
          "--lsps2-opening-fee-ppm"
          "5000"
          "--lsps2-min-opening-fee-msat"
          "1000"
          "--lsps2-min-payment-size-msat"
          "2000000"
          "--lsps2-max-payment-size-msat"
          "100000000"
          "--lsps2-over-provisioning-ppm"
          "500000"
          "--lsps2-client-trusts-lsp"
          "--lsps2-existing-client-buys"
          "open"
          "--proxy-manual-tls"
          "--proxy-vss-domain"
          "vss.example.test"
          "--proxy-vss-cert"
          "/etc/ssl/certs/vss.crt"
          "--proxy-vss-key"
          "/run/secrets/vss.key"
          "--proxy-esplora-domain"
          "esplora.example.test"
          "--proxy-esplora-cert"
          "/etc/ssl/certs/esplora.crt"
          "--proxy-esplora-key"
          "/run/secrets/esplora.key"
        ]
      )
      {
        enabled = [
          "bitcoind.regtest"
          "esplora.regtest"
          "ldk-server.regtest"
          "vss-server.regtest"
        ];
        alias = null;
        backup = null;
        proxy = {
          acme = false;
          domains = {
            esplora = "esplora.example.test";
            vss = "vss.example.test";
          };
        };
      }
    )

    (accept "routing-peers"
      (
        flags "routing-node" "regtest"
        ++ [
          "--alias"
          "routing"
          "--peer"
          "${peerUri},100000,announce=true,min=40000"
          "--peer"
          "03${builtins.substring 2 64 nodeId}@node.example.test:9735,200000"
        ]
      )
      {
        enabled = [
          "bitcoind.regtest"
          "ldk-server.regtest"
        ];
        alias = "routing";
        backup = null;
        proxy = null;
      }
    )

    (accept "metrics"
      (
        flags "private-node" "regtest"
        ++ pushFlags
        ++ [
          "--metrics-port"
          "9101"
          "--metrics-bearer-token-file"
          "/run/secrets/metrics-token"
          "--metrics-scrape-interval"
          "30s"
          "--metrics-max-disk-usage"
          "1GiB"
          "--metrics-label"
          "environment=test"
          "--metrics-label"
          "role=node"
        ]
      )
      {
        enabled = [
          "bitcoind.regtest"
          "ldk-server.regtest"
        ];
        alias = null;
        backup = null;
        proxy = null;
        metrics = {
          port = 9101;
          vmagent = true;
          url = remoteWriteUrl;
          bearerTokenFile = "/run/secrets/metrics-token";
          scrapeInterval = "30s";
          maxDiskUsagePerUrl = "1GiB";
          externalLabels = {
            environment = "test";
            role = "node";
          };
        };
      }
    )
  ];

  # Refused by tender-stack init and by the module; nixMessages = null marks a type error, which has a twin instead.
  sharedRefused = [
    {
      name = "mainnetFull";
      args = flags "full-lsp" "mainnet" ++ preset;
      cliError = "network mainnet is not offered with profile full-lsp";
      toml = head "full-lsp" "mainnet" + lsps2;
      nixMessages = [
        "tender-stack.toml: network = \"mainnet\" is not offered with profile = \"full-lsp\", since ldk-server has no mainnet instance: set network to mutinynet, testnet4, signet or regtest."
      ];
    }
    {
      name = "mainnetNoBackup";
      args = flags "wallet-backend" "mainnet";
      cliError = "network mainnet requires PostgreSQL backups";
      toml = head "wallet-backend" "mainnet";
      nixMessages = [
        "tender-stack.toml: network = \"mainnet\" with profile = \"wallet-backend\" requires [backup] in tender-stack.toml because losing a mainnet VSS database loses every client's encrypted Lightning state: configure [backup] with directory (or type = \"s3\"), or set [backup] acknowledge_no_backup = true only for disposable test setups."
      ];
    }
    {
      name = "storeSecret";
      args = flags "wallet-backend" "regtest" ++ encryptedPosixFlags storeSecret;
      cliError = "backup.encryption.passphrase_file must be outside /nix/store";
      secret = storeSecret;
      toml = head "wallet-backend" "regtest" + encryptedPosix storeSecret;
      nixMessages = null;
      passingTwin = head "wallet-backend" "regtest" + encryptedPosix "/run/secrets/pass";
    }
    {
      name = "http01Loopback";
      args = flags "wallet-backend" "regtest" ++ [
        "--proxy-acme-email"
        "ops@example.test"
        "--proxy-acme-accept-terms"
        "--proxy-vss-domain"
        "vss.example.test"
      ];
      cliError = "ACME HTTP-01 needs a non-loopback proxy.bind_addresses";
      toml = head "wallet-backend" "regtest" + ''
        [proxy.acme]
        email = "ops@example.test"
        accept_terms = true
        [proxy.vss]
        domain = "vss.example.test"
      '';
      nixMessages = [
        "services.tender-stack.proxy HTTP-01 ACME requires at least one non-loopback address in services.tender-stack.proxy.bindAddresses."
      ];
    }
    {
      name = "s3HostStyleDottedBucket";
      args = flags "wallet-backend" "regtest" ++ [
        "--backup-s3-bucket"
        "lsp.backups"
        "--backup-s3-endpoint"
        "s3.example.test"
        "--backup-s3-region"
        "us-east-1"
        "--backup-s3-key-file"
        "/run/secrets/key"
        "--backup-s3-secret-key-file"
        "/run/secrets/secret"
        "--backup-s3-path-prefix"
        "/node-a"
        "--backup-passphrase-file"
        "/run/secrets/pass"
      ];
      cliError = "backup.s3.uri_style host cannot be used with a dotted bucket name";
      toml =
        head "wallet-backend" "regtest"
        + ''
          [backup]
          type = "s3"
        ''
        + passphrase "/run/secrets/pass"
        + ''
          [backup.s3]
          bucket = "lsp.backups"
          endpoint = "s3.example.test"
          region = "us-east-1"
          key_file = "/run/secrets/key"
          secret_key_file = "/run/secrets/secret"
          path_prefix = "/node-a"
        '';
      nixMessages = [
        "services.tender-stack.vss-server.regtest.backup.s3.uriStyle \"host\" cannot be used with a dotted bucket name (lsp.backups): set services.tender-stack.vss-server.regtest.backup.s3.uriStyle = \"path\" or use a bucket name without dots."
      ];
    }
    {
      name = "nodeFirewallLoopback";
      args = flags "private-node" "regtest" ++ [
        "--node-firewall-interface"
        "eth0"
      ];
      cliError = "node.firewall_interfaces opens a port the node does not listen on";
      toml = head "private-node" "regtest" + ''
        [node]
        firewall_interfaces = ["eth0"]
      '';
      nixMessages = [
        "services.tender-stack.ldk-server.regtest.firewall.interfaces opens a port ldk-server-regtest does not listen on: set services.tender-stack.ldk-server.regtest.bindAddress to an address those interfaces reach, such as 0.0.0.0 or ::."
      ];
    }
    {
      name = "p2pBindWithoutListen";
      args = flags "private-node" "regtest" ++ [
        "--bitcoind-p2p-bind"
        "192.0.2.1"
      ];
      cliError = "bitcoind.p2p.bind requires bitcoind.p2p.listen = true";
      toml = head "private-node" "regtest" + ''
        [bitcoind.p2p]
        bind = ["192.0.2.1"]
      '';
      nixMessages = [
        "services.tender-stack.bitcoind.regtest.p2p.bind sets addresses, but p2p.listen is off (Core refuses -bind with -listen=0): enable p2p.listen or clear p2p.bind."
      ];
    }
    {
      name = "backupOverState";
      args = flags "wallet-backend" "regtest" ++ [
        "--backup-posix"
        "/var/lib/bitcoind-regtest"
      ];
      cliError = ''over "/var/lib/bitcoind-regtest"'';
      toml = head "wallet-backend" "regtest" + posix "/var/lib/bitcoind-regtest";
      nixMessages = [
        "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/bitcoind-regtest: /var/lib/bitcoind-regtest/vss-regtest-postgresql must be outside it, ideally on another disk."
      ];
    }
    {
      name = "clientTrustsUnset";
      args = flags "full-lsp" "regtest" ++ preset ++ [ "--lsps2-client-trusts-lsp" ];
      cliError = "lsps2.client_trusts_lsp needs lsps2.existing_client_buys open or splice_or_open";
      toml =
        head "full-lsp" "regtest"
        + lsps2
        + ''
          client_trusts_lsp = true
        '';
      nixMessages = [
        "tender-stack.toml: lsps2.client_trusts_lsp = true requires lsps2.existing_client_buys = \"open\" or \"splice_or_open\": unset, it is \"splice_or_fail\", which the build refuses with client_trusts_lsp on."
      ];
    }
    {
      name = "testnet4Rgs";
      args = flags "wallet-backend" "testnet4" ++ [ "--rgs" ];
      cliError = "wallet_backend.rgs.enable = true is not allowed on testnet4";
      toml = head "wallet-backend" "testnet4" + ''
        [wallet_backend.rgs]
        enable = true
      '';
      nixMessages = [
        "tender-stack.toml: wallet_backend.rgs.enable = true is not allowed with network = \"testnet4\", which RGS does not serve: remove it."
      ];
    }
    {
      name = "acmeSingleLabel";
      args = flags "wallet-backend" "regtest" ++ [
        "--proxy-acme-email"
        "ops@example.test"
        "--proxy-acme-accept-terms"
        "--proxy-acme-dns-provider"
        "cloudflare"
        "--proxy-vss-domain"
        "ggg"
      ];
      cliError = "proxy.vss.domain \"ggg\" is a single label";
      toml = head "wallet-backend" "regtest" + ''
        [proxy.acme]
        email = "ops@example.test"
        accept_terms = true
        dns_provider = "cloudflare"
        [proxy.vss]
        domain = "ggg"
      '';
      nixMessages = [
        "tender-stack.toml: proxy.vss.domain = \"ggg\" is a single label: ACME needs a fully qualified domain name."
      ];
    }
    {
      name = "acmeEmail";
      args = flags "wallet-backend" "regtest" ++ [
        "--proxy-acme-email"
        "ops@localhost"
        "--proxy-acme-accept-terms"
        "--proxy-acme-dns-provider"
        "cloudflare"
        "--proxy-vss-domain"
        "vss.example.test"
      ];
      cliError = "proxy.acme.email";
      toml = head "wallet-backend" "regtest" + ''
        [proxy.acme]
        email = "ops@localhost"
        accept_terms = true
        dns_provider = "cloudflare"
        [proxy.vss]
        domain = "vss.example.test"
      '';
      nixMessages = [
        "tender-stack.toml: proxy.acme.email is not an address such as admin@example.com."
      ];
    }
    {
      name = "acmeDnsProvider";
      args = flags "wallet-backend" "regtest" ++ [
        "--proxy-acme-email"
        "ops@example.test"
        "--proxy-acme-accept-terms"
        "--proxy-acme-dns-provider"
        "cloud flare"
        "--proxy-vss-domain"
        "vss.example.test"
      ];
      cliError = "proxy.acme.dns_provider";
      toml = head "wallet-backend" "regtest" + ''
        [proxy.acme]
        email = "ops@example.test"
        accept_terms = true
        dns_provider = "cloud flare"
        [proxy.vss]
        domain = "vss.example.test"
      '';
      nixMessages = [
        "tender-stack.toml: proxy.acme.dns_provider is not a lego provider code, such as cloudflare, route53 or rfc2136."
      ];
    }
    {
      name = "duplicatePeer";
      args = flags "private-node" "regtest" ++ [
        "--peer"
        "${peerUri},100000"
        "--peer"
        "${peerUri},200000"
      ];
      cliError = "peers lists node ${nodeId} more than once";
      toml =
        head "private-node" "regtest"
        + peerTable "capacity_sats = 100000"
        + peerTable "capacity_sats = 200000";
      nixMessages = [
        "tender-stack.toml: [[peers]] lists node ${nodeId} more than once: keep one entry for each node."
      ];
    }
    {
      name = "peerBelowMinimum";
      args = flags "private-node" "regtest" ++ [
        "--peer"
        "${peerUri},100000,min=100001"
      ];
      cliError = "capacity_sats 100000 is below min_channel_sats 100001";
      toml =
        head "private-node" "regtest"
        + peerTable ''
          capacity_sats = 100000
          min_channel_sats = 100001
        '';
      nixMessages = [
        "tender-stack.toml: [[peers]] ${nodeId}: capacity_sats 100000 is below min_channel_sats 100001."
      ];
    }
    {
      name = "peerAnnouncePrivate";
      args = flags "private-node" "regtest" ++ [
        "--peer"
        "${peerUri},100000,announce=true"
      ];
      cliError = "announce = true needs a node that can announce";
      toml =
        head "private-node" "regtest"
        + peerTable ''
          capacity_sats = 100000
          announce = true
        '';
      nixMessages = [
        "tender-stack.toml: [[peers]] ${nodeId}: announce = true needs a node that can announce: set node.alias on routing-node or full-lsp, or remove announce."
      ];
    }
    {
      name = "peerAnnounceNoAlias";
      args =
        flags "full-lsp" "regtest"
        ++ preset
        ++ [
          "--peer"
          "${peerUri},100000,announce=true"
        ];
      cliError = "announce = true needs a node that can announce";
      toml =
        head "full-lsp" "regtest"
        + lsps2
        + peerTable ''
          capacity_sats = 100000
          announce = true
        '';
      nixMessages = [
        "tender-stack.toml: [[peers]] ${nodeId}: announce = true needs a node that can announce: set node.alias on routing-node or full-lsp, or remove announce."
      ];
    }
    {
      name = "peerCapacityRange";
      args = flags "private-node" "regtest" ++ [
        "--peer"
        "${peerUri},999"
      ];
      cliError = "peers.capacity_sats 999 is outside 1000 to 100000000000";
      toml = head "private-node" "regtest" + peerTable "capacity_sats = 999";
      nixMessages = null;
      passingTwin =
        head "private-node" "regtest"
        + peerTable ''
          capacity_sats = 2000
        '';
    }
    {
      name = "peerUriPort";
      args = flags "private-node" "regtest" ++ [
        "--peer"
        "${badPortPeer},100000"
      ];
      cliError = "peers.uri";
      toml = head "private-node" "regtest" + ''
        [[peers]]
        uri = "${badPortPeer}"
        capacity_sats = 100000
      '';
      nixMessages = null;
      passingTwin = head "private-node" "regtest" + peerTable "capacity_sats = 100000";
    }
    {
      name = "p2pPortZero";
      args = flags "private-node" "regtest" ++ [
        "--bitcoind-p2p-port"
        "0"
      ];
      cliError = "bitcoind.p2p.port 0 is outside 1 to 65535";
      toml = head "private-node" "regtest" + ''
        [bitcoind.p2p]
        port = 0
      '';
      nixMessages = null;
      passingTwin = head "private-node" "regtest" + ''
        [bitcoind.p2p]
        port = 1
      '';
    }
    (
      badMetric "metricsStoreToken"
        (
          pushFlags
          ++ [
            "--metrics-bearer-token-file"
            storeSecret
          ]
        )
        "metrics.remote_write_bearer_token_file must be outside /nix/store"
        (pushTable "remote_write_bearer_token_file = \"${storeSecret}\"")
        (pushTable "remote_write_bearer_token_file = \"/run/secrets/token\"")
      // {
        secret = storeSecret;
      }
    )
    (badMetric "metricsPercentToken"
      (
        pushFlags
        ++ [
          "--metrics-bearer-token-file"
          "/run/secrets/%n"
        ]
      )
      "metrics.remote_write_bearer_token_file must not contain '%'"
      (pushTable "remote_write_bearer_token_file = \"/run/secrets/%n\"")
      (pushTable "remote_write_bearer_token_file = \"/run/secrets/token\"")
    )
    (
      badMetric "metricsUrlUserinfo"
        [
          "--metrics-remote-write-url"
          "https://writer:hunter2@metrics.example.test/write"
        ]
        "metrics.remote_write_url is not an http or https URL"
        (metricsTable "remote_write_url = \"https://writer:hunter2@metrics.example.test/write\"")
        (pushTable "")
      // {
        secret = "hunter2";
      }
    )
    (badMetric "metricsUrlComma"
      [
        "--metrics-remote-write-url"
        "${remoteWriteUrl},${remoteWriteUrl}"
      ]
      "metrics.remote_write_url is not an http or https URL"
      (metricsTable "remote_write_url = \"${remoteWriteUrl},${remoteWriteUrl}\"")
      (pushTable "")
    )
    (badMetric "metricsScrapeInterval"
      (
        pushFlags
        ++ [
          "--metrics-scrape-interval"
          "0s"
        ]
      )
      "metrics.scrape_interval"
      (pushTable "scrape_interval = \"0s\"")
      (pushTable "scrape_interval = \"1s\"")
    )
    (badMetric "metricsDiskUsage"
      (
        pushFlags
        ++ [
          "--metrics-max-disk-usage"
          "100"
        ]
      )
      "metrics.max_disk_usage_per_url"
      (pushTable "max_disk_usage_per_url = \"100\"")
      (pushTable "max_disk_usage_per_url = \"100MB\"")
    )
    # The module's parser refuses the key before any rule reads it.
    (badMetric "metricsLabelUnderscore"
      (
        pushFlags
        ++ [
          "--metrics-label"
          "_a=b"
        ]
      )
      "metrics.external_labels name \"_a\""
      (pushTable "external_labels = { _a = \"b\" }")
      (pushTable "external_labels = { a = \"b\" }")
    )
    (needsUrl "metricsTokenNoUrl" "remote_write_bearer_token_file" [
      "--metrics-bearer-token-file"
      "/run/secrets/token"
    ] (metricsTable "remote_write_bearer_token_file = \"/run/secrets/token\""))
    (needsUrl "metricsIntervalNoUrl" "scrape_interval" [
      "--metrics-scrape-interval"
      "30s"
    ] (metricsTable "scrape_interval = \"30s\""))
    (needsUrl "metricsDiskNoUrl" "max_disk_usage_per_url" [
      "--metrics-max-disk-usage"
      "1GB"
    ] (metricsTable "max_disk_usage_per_url = \"1GB\""))
    (needsUrl "metricsLabelNoUrl" "external_labels" [
      "--metrics-label"
      "a=b"
    ] (metricsTable "external_labels = { a = \"b\" }"))
    {
      name = "metricsLabelName";
      args =
        flags "private-node" "regtest"
        ++ pushFlags
        ++ [
          "--metrics-label"
          "bad-name=b"
        ];
      cliError = "metrics.external_labels name \"bad-name\"";
      toml = head "private-node" "regtest" + pushTable "external_labels = { bad-name = \"b\" }";
      nixMessages = [
        "tender-stack.toml: metrics.external_labels name \"bad-name\" must be a letter, then letters, digits and '_'."
      ];
    }
    {
      name = "metricsLabelValue";
      args =
        flags "private-node" "regtest"
        ++ pushFlags
        ++ [
          "--metrics-label"
          "a=b\nc"
        ];
      cliError = "metrics.external_labels.a must hold no control character";
      toml = head "private-node" "regtest" + pushTable ''external_labels = { a = "b\nc" }'';
      nixMessages = [
        "tender-stack.toml: metrics.external_labels.a must hold no control character."
      ];
    }
    {
      name = "backupOverVmagent";
      args =
        flags "wallet-backend" "regtest"
        ++ pushFlags
        ++ [
          "--backup-posix"
          "/var/lib/tender-stack-vmagent"
        ];
      cliError = ''over "/var/lib/tender-stack-vmagent"'';
      toml = head "wallet-backend" "regtest" + posix "/var/lib/tender-stack-vmagent" + pushTable "";
      nixMessages = [
        "services.tender-stack.vss-server.regtest.backup.directory overlaps /var/lib/tender-stack-vmagent: /var/lib/tender-stack-vmagent/vss-regtest-postgresql must be outside it, ideally on another disk."
      ];
    }
  ];

  # Refused by tender-stack init, accepted by the module (specs/deployment-and-bootstrap.md).
  cliStricter = [
    {
      name = "unhashedStoreSecret";
      args = flags "wallet-backend" "regtest" ++ encryptedPosixFlags unhashedStoreSecret;
      cliError = "backup.encryption.passphrase_file must be outside /nix/store";
      secret = unhashedStoreSecret;
      toml = head "wallet-backend" "regtest" + encryptedPosix unhashedStoreSecret;
    }
    {
      name = "blankAlias";
      args = flags "routing-node" "regtest" ++ [
        "--alias"
        "   "
      ];
      cliError = "must be 1 to 32 bytes, not all spaces";
      toml = head "routing-node" "regtest" + ''
        [node]
        alias = "   "
      '';
    }
    {
      name = "interfaceName";
      args = flags "private-node" "regtest" ++ [
        "--node-bind"
        "0.0.0.0"
        "--node-firewall-interface"
        "a-name-too-long-0"
      ];
      cliError = "is not an interface name";
      toml = head "private-node" "regtest" + ''
        [node]
        bind_address = "0.0.0.0"
        firewall_interfaces = ["a-name-too-long-0"]
      '';
    }
    {
      name = "rgsPeerPort";
      args = flags "wallet-backend" "regtest" ++ [
        "--rgs"
        "--rgs-peer"
        badPortPeer
      ];
      cliError = "wallet_backend.rgs.peers";
      toml = head "wallet-backend" "regtest" + ''
        [wallet_backend.rgs]
        enable = true
        peers = ["${badPortPeer}"]
      '';
    }
  ];
}
