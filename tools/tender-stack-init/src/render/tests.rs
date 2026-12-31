use super::*;

fn s(v: &str) -> String {
    v.to_owned()
}

const HEADER: &str = "# Written by tender-stack init (specs/deployment-and-bootstrap.md). Secrets are named by file path, never written here.\n\
                      schema_version = 1\n";

fn deployment(network: Network, profile: ProfileConfig) -> Deployment {
    Deployment {
        network,
        host: HostConfig::default(),
        bitcoind: BitcoindConfig::default(),
        profile,
        metrics: None,
    }
}

#[test]
fn escapes_every_control_character() {
    assert_eq!(
        quote("a\"\\\u{8}\t\n\u{c}\r\0\u{1b}\u{1f}\u{7f}é"),
        "\"a\\\"\\\\\\b\\t\\n\\f\\r\\u0000\\u001B\\u001F\\u007Fé\""
    );
}

#[test]
fn private_node_with_every_bitcoind_and_node_key() {
    let mut d = deployment(
        Network::Regtest,
        ProfileConfig::PrivateNode(PrivateNodeConfig {
            listener: NodeListener {
                bind_address: Some(s("0.0.0.0")),
                firewall_interfaces: Some(vec![s("eth0")]),
                log_level: Some(LogLevel::Debug),
            },
            peers: Vec::new(),
        }),
    );
    d.host = HostConfig {
        hostname: Some(s("node")),
        hardened: false,
    };
    d.bitcoind = BitcoindConfig {
        txindex: Some(true),
        db_cache: Some(4096),
        p2p: Some(BitcoindP2pConfig {
            listen: Some(true),
            port: Some(18444),
            bind: Some(vec![s("127.0.0.1"), s("::1")]),
            firewall_interfaces: None,
        }),
    };
    let expected = r#"profile = "private-node"
network = "regtest"

[host]
hardened = false
hostname = "node"

[bitcoind]
txindex = true
db_cache = 4096

[bitcoind.p2p]
listen = true
port = 18444
bind = ["127.0.0.1", "::1"]
# firewall_interfaces = ["eth0"]  # example; default none

[node]
bind_address = "0.0.0.0"
firewall_interfaces = ["eth0"]
log_level = "Debug"

# [metrics]  # example; Prometheus node_exporter on loopback
# node_exporter_port = 9100  # default
# remote_write_url = "https://metrics.example.com/api/v1/write"  # example; pushes with vmagent

# [[peers]]  # example; a channel to open
# uri = "<node id>@203.0.113.10:19735"  # example
# capacity_sats = 100000  # example
"#;
    assert_eq!(render(&d), format!("{HEADER}{expected}"));
}

#[test]
fn listening_everywhere_is_commented() {
    let mut d = deployment(
        Network::Regtest,
        ProfileConfig::PrivateNode(PrivateNodeConfig::default()),
    );
    d.bitcoind.p2p = Some(BitcoindP2pConfig {
        listen: Some(true),
        ..Default::default()
    });
    let out = render(&d);
    assert!(
        out.contains(
            "\n[bitcoind.p2p]\nlisten = true  # without bind, Bitcoin Core listens on every interface\n# port = 18444  # default\n"
        ),
        "{out}"
    );
    assert!(!out.contains("\n[node]"), "{out}");
}

#[test]
fn full_lsp_with_s3_and_manual_tls() {
    let d = deployment(
        Network::Mutinynet,
        ProfileConfig::FullLsp(FullLspConfig {
            alias: Some(s("lsp")),
            announcement_addresses: Some(vec![s("203.0.113.10:9735")]),
            listener: NodeListener::default(),
            lsps2: Lsps2Config {
                client_trusts_lsp: Some(true),
                disable_client_reserve: Some(false),
                existing_client_buys: Some(ExistingClientBuys::SpliceOrOpen),
                min_channel_lifetime: Some(1),
                max_client_to_self_delay: Some(2),
                inbound_splice_min_depth: Some(3),
                ..Lsps2Config::default_preset()
            },
            stack: WalletStack {
                wallet: WalletBackendConfig {
                    fulcrum_enable: true,
                    rgs_enable: Some(true),
                    rgs_peers: None,
                },
                backup: Some(BackupConfig::S3(S3Backup {
                    passphrase_file: s("/run/secrets/pass"),
                    bucket: s("lsp-backups"),
                    endpoint: s("s3.example.test"),
                    region: s("us-east-1"),
                    key_file: s("/run/secrets/key"),
                    secret_key_file: s("/run/secrets/secret"),
                    uri_style: S3UriStyle::Path,
                    path_prefix: s("/node-a"),
                })),
                proxy: Some(ProxyConfig {
                    bind_addresses: Some(vec![s("0.0.0.0")]),
                    firewall_interfaces: None,
                    http_redirect: Some(true),
                    tls: ProxyTls::Manual,
                    vss: Some(VssVhostConfig {
                        vhost: VhostConfig {
                            domain: s("vss.example.test"),
                            ssl_certificate: Some(s("/etc/ssl/vss.crt")),
                            ssl_certificate_key: Some(s("/run/secrets/vss.key")),
                        },
                        max_request_body_size: Some(1024),
                    }),
                    esplora: None,
                    rgs: None,
                }),
            },
            peers: Vec::new(),
        }),
    );
    let expected = r#"profile = "full-lsp"
network = "mutinynet"

[host]
hardened = true
# hostname = "node"  # example

# [bitcoind]  # Bitcoin Core
# txindex = true  # default with Fulcrum
# db_cache = 4096  # example, MiB; default is Bitcoin Core's

# [bitcoind.p2p]  # inbound peers; listen = true without bind listens on every interface
# listen = false  # default
# port = 38333  # default
# bind = ["127.0.0.1"]  # example; default is every interface
# firewall_interfaces = ["eth0"]  # example; default none

[node]
alias = "lsp"
announcement_addresses = ["203.0.113.10:9735"]
# bind_address = "127.0.0.1"  # default
# firewall_interfaces = ["eth0"]  # example; default none
# log_level = "Info"  # default

[lsps2]
advertise_service = false
opening_fee_ppm = 10000
min_opening_fee_msat = 0
min_payment_size_msat = 1010102
max_payment_size_msat = 250000000
over_provisioning_ppm = 1000000
min_channel_lifetime = 1
max_client_to_self_delay = 2
client_trusts_lsp = true
disable_client_reserve = false
existing_client_buys = "splice_or_open"
inbound_splice_min_depth = 3

[wallet_backend.fulcrum]
enable = true

[wallet_backend.rgs]
enable = true
# peers = ["<node id>@203.0.113.10:39735"]  # example; default is public peers

[backup]
type = "s3"

[backup.encryption]
enable = true
passphrase_file = "/run/secrets/pass"

[backup.s3]
bucket = "lsp-backups"
endpoint = "s3.example.test"
region = "us-east-1"
key_file = "/run/secrets/key"
secret_key_file = "/run/secrets/secret"
uri_style = "path"
path_prefix = "/node-a"

[proxy]
bind_addresses = ["0.0.0.0"]
http_redirect = true

[proxy.acme]
enable = false

[proxy.vss]
domain = "vss.example.test"
ssl_certificate = "/etc/ssl/vss.crt"
ssl_certificate_key = "/run/secrets/vss.key"
max_request_body_size = 1024

# [metrics]  # example; Prometheus node_exporter on loopback
# node_exporter_port = 9100  # default
# remote_write_url = "https://metrics.example.com/api/v1/write"  # example; pushes with vmagent

# [[peers]]  # example; a channel to open
# uri = "<node id>@203.0.113.10:39735"  # example
# capacity_sats = 100000  # example
"#;
    assert_eq!(render(&d), format!("{HEADER}{expected}"));
}

#[test]
fn wallet_backend_with_posix_backup_and_acme() {
    let d = deployment(
        Network::Mainnet,
        ProfileConfig::WalletBackend(WalletStack {
            wallet: WalletBackendConfig::default(),
            backup: Some(BackupConfig::Posix {
                directory: s("/mnt/backup"),
                encryption_passphrase_file: Some(s("/run/secrets/pass")),
            }),
            proxy: Some(ProxyConfig {
                bind_addresses: None,
                firewall_interfaces: Some(vec![s("eth0")]),
                http_redirect: None,
                tls: ProxyTls::Acme {
                    email: Some(s("ops@example.test")),
                    accept_terms: true,
                    dns_provider: Some(s("dns")),
                    environment_file: Some(s("/run/secrets/env")),
                },
                vss: None,
                esplora: Some(VhostConfig {
                    domain: s("esplora.example.test"),
                    ssl_certificate: None,
                    ssl_certificate_key: None,
                }),
                rgs: None,
            }),
        }),
    );
    let expected = r#"profile = "wallet-backend"
network = "mainnet"

[host]
hardened = true
# hostname = "node"  # example

# [bitcoind]  # Bitcoin Core
# txindex = false  # default
# db_cache = 4096  # example, MiB; default is Bitcoin Core's

# [bitcoind.p2p]  # inbound peers; listen = true without bind listens on every interface
# listen = false  # default
# port = 8333  # default
# bind = ["127.0.0.1"]  # example; default is every interface
# firewall_interfaces = ["eth0"]  # example; default none

# [wallet_backend.fulcrum]  # Electrum server
# enable = false  # default

# [wallet_backend.rgs]  # rapid gossip sync
# enable = true  # default
# peers = ["<node id>@203.0.113.10:9735"]  # example; default is public peers

[backup]
type = "posix"
directory = "/mnt/backup"

[backup.encryption]
enable = true
passphrase_file = "/run/secrets/pass"

[proxy]
firewall_interfaces = ["eth0"]

[proxy.acme]
email = "ops@example.test"
accept_terms = true
dns_provider = "dns"
environment_file = "/run/secrets/env"

[proxy.esplora]
domain = "esplora.example.test"

# [metrics]  # example; Prometheus node_exporter on loopback
# node_exporter_port = 9100  # default
# remote_write_url = "https://metrics.example.com/api/v1/write"  # example; pushes with vmagent
"#;
    assert_eq!(render(&d), format!("{HEADER}{expected}"));

    let mut ack = d;
    if let ProfileConfig::WalletBackend(ref mut stack) = ack.profile {
        stack.backup = Some(BackupConfig::AcknowledgedNone);
    }
    assert!(render(&ack).contains("[backup]\nacknowledge_no_backup = true\n"));
}

fn minimal(network: Network, kind: ProfileKind) -> Deployment {
    let profile = match kind {
        ProfileKind::PrivateNode => ProfileConfig::PrivateNode(PrivateNodeConfig::default()),
        ProfileKind::RoutingNode => ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: s("routing"),
            announcement_addresses: None,
            listener: NodeListener::default(),
            peers: Vec::new(),
        }),
        ProfileKind::WalletBackend => ProfileConfig::WalletBackend(WalletStack::default()),
        ProfileKind::FullLsp => ProfileConfig::FullLsp(FullLspConfig {
            alias: None,
            announcement_addresses: None,
            listener: NodeListener::default(),
            lsps2: Lsps2Config::default_preset(),
            stack: WalletStack::default(),
            peers: Vec::new(),
        }),
    };
    deployment(network, profile)
}

/// Each table named in the output, commented or not, and each commented key as `table.key`.
fn tables_and_unset_keys(out: &str) -> (Vec<&str>, Vec<String>) {
    let (mut tables, mut keys, mut table) = (Vec::new(), Vec::new(), "");
    for line in out.lines().skip(1) {
        let (commented, text) = match line.strip_prefix("# ") {
            Some(text) => (true, text),
            None => (false, line),
        };
        let header = text.strip_prefix("[[").or_else(|| text.strip_prefix('['));
        if let Some((name, _)) = header.and_then(|t| t.split_once(']')) {
            table = name;
            tables.push(name);
        } else if commented {
            let (key, value) = text.split_once(" = ").expect("a commented key or table");
            assert!(value.contains("  # "), "no hint: {line}");
            keys.push(format!("{table}.{key}"));
        }
    }
    (tables, keys)
}

#[test]
fn comments_only_what_the_profile_and_network_accept() {
    for &network in Network::ALL {
        for &kind in ProfileKind::ALL {
            let out = render(&minimal(network, kind));
            let (tables, keys) = tables_and_unset_keys(&out);
            let has = |table: &str| tables.contains(&table);
            let case = format!("{network} {kind}: {out}");
            let node = kind != ProfileKind::WalletBackend;
            let stack = matches!(kind, ProfileKind::WalletBackend | ProfileKind::FullLsp);
            let rgs = network != Network::Testnet4;
            assert_eq!(has("node"), node, "{case}");
            assert_eq!(has("lsps2"), kind == ProfileKind::FullLsp, "{case}");
            for table in ["wallet_backend.fulcrum", "backup", "proxy"] {
                assert_eq!(has(table), stack, "{table} {case}");
            }
            assert_eq!(has("wallet_backend.rgs"), stack && rgs, "{case}");
            let rgs_on = matches!(network, Network::Mainnet | Network::Mutinynet);
            assert_eq!(has("proxy.rgs"), stack && rgs_on, "{case}");
            assert_eq!(
                keys.contains(&s("node.alias")),
                kind == ProfileKind::FullLsp,
                "{case}"
            );
            assert_eq!(
                keys.contains(&s("node.announcement_addresses")),
                matches!(kind, ProfileKind::RoutingNode | ProfileKind::FullLsp)
                    && network != Network::Mainnet,
                "{case}"
            );
        }
    }
}

#[test]
fn examples_use_the_networks_ports() {
    for (network, node, bitcoind) in [
        (Network::Mutinynet, 39735, 38333),
        (Network::Testnet4, 49735, 48333),
        (Network::Signet, 59735, 58333),
        (Network::Regtest, 19735, 18444),
    ] {
        let out = render(&minimal(network, ProfileKind::FullLsp));
        for line in [
            format!("\n# announcement_addresses = [\"203.0.113.10:{node}\"]  # "),
            format!("\n# port = {bitcoind}  # default\n"),
        ] {
            assert!(out.contains(&line), "{line}: {out}");
        }
    }
}

#[test]
fn unset_keys_are_never_active() {
    let out = render(&minimal(Network::Mutinynet, ProfileKind::FullLsp));
    let active: Vec<&str> = out
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .collect();
    assert_eq!(
        active,
        [
            "schema_version = 1",
            "profile = \"full-lsp\"",
            "network = \"mutinynet\"",
            "[host]",
            "hardened = true",
            "[lsps2]",
            "advertise_service = false",
            "opening_fee_ppm = 10000",
            "min_opening_fee_msat = 0",
            "min_payment_size_msat = 1010102",
            "max_payment_size_msat = 250000000",
            "over_provisioning_ppm = 1000000",
        ]
    );
}

#[test]
fn txindex_hint_follows_fulcrum() {
    let mut stack = WalletStack::default();
    let off = render(&deployment(
        Network::Mainnet,
        ProfileConfig::WalletBackend(stack.clone()),
    ));
    assert!(off.contains("\n# txindex = false  # default\n"), "{off}");
    stack.wallet.fulcrum_enable = true;
    let on = render(&deployment(
        Network::Mainnet,
        ProfileConfig::WalletBackend(stack),
    ));
    assert!(
        on.contains("\n# txindex = true  # default with Fulcrum\n"),
        "{on}"
    );
}

fn peer() -> Peer {
    Peer {
        uri: format!("02{}@203.0.113.10:9735", "a".repeat(64)),
        capacity_sats: 100_000,
        announce: None,
        min_channel_sats: None,
    }
}

#[test]
fn peers_render_last_with_only_the_keys_set() {
    let second = Peer {
        announce: Some(false),
        min_channel_sats: Some(40_000),
        ..peer()
    };
    let out = render(&deployment(
        Network::Regtest,
        ProfileConfig::PrivateNode(PrivateNodeConfig {
            listener: NodeListener::default(),
            peers: vec![peer(), second],
        }),
    ));
    let uri = peer().uri;
    let tables = format!(
        "\n[[peers]]\nuri = \"{uri}\"\ncapacity_sats = 100000\n\
         \n[[peers]]\nuri = \"{uri}\"\ncapacity_sats = 100000\nannounce = false\nmin_channel_sats = 40000\n"
    );
    assert!(out.ends_with(&tables), "{out}");
    assert!(!out.contains("# [[peers]]"), "{out}");
}

#[test]
fn the_peer_example_is_for_node_profiles_on_a_node_network() {
    for &network in Network::ALL {
        for &kind in ProfileKind::ALL {
            let out = render(&minimal(network, kind));
            let example = network.node_p2p_port().map(|port| {
                format!(
                    "\n# [[peers]]  # example; a channel to open\n\
                     # uri = \"<node id>@203.0.113.10:{port}\"  # example\n\
                     # capacity_sats = 100000  # example\n"
                )
            });
            match example.filter(|_| kind != ProfileKind::WalletBackend) {
                Some(example) => assert!(out.ends_with(&example), "{network} {kind}: {out}"),
                None => assert!(!out.contains("[[peers]]"), "{network} {kind}: {out}"),
            }
        }
    }
}

#[test]
fn a_metrics_table_precedes_the_peers() {
    let mut d = minimal(Network::Regtest, ProfileKind::PrivateNode);
    d.metrics = Some(MetricsConfig::default());
    assert!(render(&d).contains("\n[metrics]\n\n# [[peers]]"));
    d.metrics = Some(MetricsConfig {
        remote_write_url: Some(s("https://h/write")),
        external_labels: [(s("b"), s("2")), (s("a"), s("\"1"))].into(),
        ..MetricsConfig::default()
    });
    let expected = "\n[metrics]\nremote_write_url = \"https://h/write\"\n\
                    \n[metrics.external_labels]\na = \"\\\"1\"\nb = \"2\"\n\
                    \n# [[peers]]";
    let out = render(&d);
    assert!(out.contains(expected), "{out}");
}
