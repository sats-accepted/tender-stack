use super::*;
use ValidationError as V;

fn s(v: &str) -> String {
    v.to_owned()
}

fn list(v: &[&str]) -> Option<Vec<String>> {
    Some(v.iter().map(|x| s(x)).collect())
}

fn deployment(network: Network, profile: ProfileConfig) -> Deployment {
    Deployment {
        network,
        host: HostConfig::default(),
        bitcoind: BitcoindConfig::default(),
        profile,
        metrics: None,
    }
}

fn private(network: Network) -> Deployment {
    deployment(
        network,
        ProfileConfig::PrivateNode(PrivateNodeConfig::default()),
    )
}

fn wallet(network: Network, stack: WalletStack) -> Deployment {
    deployment(network, ProfileConfig::WalletBackend(stack))
}

fn full_config() -> FullLspConfig {
    FullLspConfig {
        alias: None,
        announcement_addresses: None,
        listener: NodeListener::default(),
        lsps2: Lsps2Config::default_preset(),
        stack: WalletStack::default(),
        peers: Vec::new(),
    }
}

fn full(network: Network, config: FullLspConfig) -> Deployment {
    deployment(network, ProfileConfig::FullLsp(config))
}

fn with_node(listener: NodeListener) -> Vec<V> {
    validate(&deployment(
        Network::Regtest,
        ProfileConfig::PrivateNode(PrivateNodeConfig {
            listener,
            peers: Vec::new(),
        }),
    ))
}

fn routing(alias: &str, addresses: &[&str]) -> Vec<V> {
    validate(&deployment(
        Network::Signet,
        ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: s(alias),
            announcement_addresses: list(addresses),
            listener: NodeListener::default(),
            peers: Vec::new(),
        }),
    ))
}

fn with_lsps2(change: impl FnOnce(&mut Lsps2Config)) -> Vec<V> {
    let mut config = full_config();
    change(&mut config.lsps2);
    validate(&full(Network::Mutinynet, config))
}

fn with_rgs(network: Network, enable: Option<bool>, peers: Option<Vec<String>>) -> Vec<V> {
    validate(&wallet(
        network,
        WalletStack {
            wallet: WalletBackendConfig {
                rgs_enable: enable,
                rgs_peers: peers,
                ..Default::default()
            },
            ..Default::default()
        },
    ))
}

fn peer() -> String {
    format!("02{}@node.example.test:9735", "a".repeat(64))
}

fn with_backup(network: Network, backup: BackupConfig) -> Vec<V> {
    validate(&wallet(
        network,
        WalletStack {
            backup: Some(backup),
            ..Default::default()
        },
    ))
}

fn posix(directory: &str) -> BackupConfig {
    BackupConfig::Posix {
        directory: s(directory),
        encryption_passphrase_file: None,
    }
}

fn s3() -> S3Backup {
    S3Backup {
        passphrase_file: s("/run/secrets/pass"),
        bucket: s("lsp-backups"),
        endpoint: s("s3.example.test"),
        region: s("us-east-1"),
        key_file: s("/run/secrets/key"),
        secret_key_file: s("/run/secrets/secret"),
        uri_style: S3UriStyle::Host,
        path_prefix: s("/node-a"),
    }
}

fn with_s3(change: impl FnOnce(&mut S3Backup)) -> Vec<V> {
    let mut b = s3();
    change(&mut b);
    with_backup(Network::Regtest, BackupConfig::S3(b))
}

fn vhost(domain: &str) -> VhostConfig {
    VhostConfig {
        domain: s(domain),
        ssl_certificate: None,
        ssl_certificate_key: None,
    }
}

fn acme_proxy() -> ProxyConfig {
    ProxyConfig {
        bind_addresses: list(&["0.0.0.0"]),
        firewall_interfaces: None,
        http_redirect: None,
        tls: ProxyTls::Acme {
            email: Some(s("ops@example.test")),
            accept_terms: true,
            dns_provider: None,
            environment_file: None,
        },
        vss: None,
        esplora: Some(vhost("esplora.example.test")),
        rgs: None,
    }
}

fn manual_proxy() -> ProxyConfig {
    let mut esplora = vhost("esplora.example.test");
    esplora.ssl_certificate = Some(s("/etc/ssl/esplora.crt"));
    esplora.ssl_certificate_key = Some(s("/run/secrets/esplora.key"));
    ProxyConfig {
        tls: ProxyTls::Manual,
        esplora: Some(esplora),
        ..acme_proxy()
    }
}

fn with_proxy_on(network: Network, proxy: ProxyConfig) -> Vec<V> {
    validate(&wallet(
        network,
        WalletStack {
            proxy: Some(proxy),
            ..Default::default()
        },
    ))
}

fn with_proxy(change: impl FnOnce(&mut ProxyConfig)) -> Vec<V> {
    let mut p = acme_proxy();
    change(&mut p);
    with_proxy_on(Network::Mutinynet, p)
}

fn set_acme(
    p: &mut ProxyConfig,
    new_email: Option<&str>,
    new_terms: bool,
    provider: Option<&str>,
    env: Option<&str>,
) {
    p.tls = ProxyTls::Acme {
        email: new_email.map(s),
        accept_terms: new_terms,
        dns_provider: provider.map(s),
        environment_file: env.map(s),
    };
}

#[test]
fn defaults_of_every_profile_pass() {
    assert_eq!(validate(&private(Network::Regtest)), []);
    assert_eq!(routing("node", &[]), []);
    for network in Network::ALL {
        let mut stack = WalletStack::default();
        if *network == Network::Mainnet {
            stack.backup = Some(BackupConfig::Posix {
                directory: s("/mnt/backup"),
                encryption_passphrase_file: None,
            });
        }
        let d = wallet(*network, stack);
        assert_eq!(validate(&d), [], "{network}");
    }
    assert_eq!(validate(&full(Network::Mutinynet, full_config())), []);
}

#[test]
fn mainnet_is_wallet_backend_only() {
    assert_eq!(
        validate(&private(Network::Mainnet)),
        [V::MainnetUnsupported {
            profile: ProfileKind::PrivateNode
        }]
    );
    assert_eq!(
        validate(&full(Network::Mainnet, full_config())),
        [V::MainnetUnsupported {
            profile: ProfileKind::FullLsp
        }]
    );
    assert_eq!(
        validate(&wallet(Network::Mainnet, WalletStack::default())),
        [V::MainnetBackupRequired]
    );
    assert_eq!(
        validate(&wallet(
            Network::Mainnet,
            WalletStack {
                backup: Some(BackupConfig::Posix {
                    directory: s("/mnt/backup"),
                    encryption_passphrase_file: None,
                }),
                ..WalletStack::default()
            }
        )),
        []
    );
    assert_eq!(
        validate(&wallet(
            Network::Mainnet,
            WalletStack {
                backup: Some(BackupConfig::AcknowledgedNone),
                ..WalletStack::default()
            }
        )),
        []
    );
}

#[test]
fn hostname() {
    let check = |h: &str| {
        let mut d = private(Network::Regtest);
        d.host.hostname = Some(s(h));
        validate(&d)
    };
    for ok in ["a", "node-1", &"a".repeat(63)] {
        assert_eq!(check(ok), [], "{ok}");
    }
    for bad in ["", "-a", "a-", "a_b", "a.b", &"a".repeat(64)] {
        assert_eq!(check(bad), [V::InvalidHostname { value: s(bad) }], "{bad}");
    }
}

#[test]
fn alias_bytes_blank_and_newlines() {
    assert_eq!(routing(&"a".repeat(32), &[]), []);
    for bad in ["", "   ", "a\nb", "a\rb", &"a".repeat(33), &"é".repeat(17)] {
        assert_eq!(
            routing(bad, &[]),
            [V::InvalidAlias { value: s(bad) }],
            "{bad:?}"
        );
    }
}

#[test]
fn db_cache_bounds() {
    let check = |v| {
        let mut d = private(Network::Regtest);
        d.bitcoind.db_cache = Some(v);
        validate(&d)
    };
    assert_eq!(check(4), []);
    assert_eq!(check(16384), []);
    assert_eq!(check(3), [V::InvalidDbCache { value: 3 }]);
    assert_eq!(check(16385), [V::InvalidDbCache { value: 16385 }]);
}

#[test]
fn lsps2_msat_and_bounds() {
    assert_eq!(
        with_lsps2(|l| l.min_opening_fee_msat = -1),
        [V::InvalidMsat {
            field: "lsps2.min_opening_fee_msat",
            value: -1
        }]
    );
    assert_eq!(with_lsps2(|l| l.min_payment_size_msat = 0), []);
    assert_eq!(with_lsps2(|l| l.max_payment_size_msat = i64::MAX), []);
    assert_eq!(
        with_lsps2(|l| l.min_payment_size_msat = 250_000_001),
        [V::Lsps2PaymentBounds {
            min_msat: 250_000_001,
            max_msat: 250_000_000
        }]
    );
}

#[test]
fn client_trusts_lsp() {
    for existing in [None, Some(ExistingClientBuys::SpliceOrFail)] {
        assert_eq!(
            with_lsps2(|l| {
                l.client_trusts_lsp = Some(true);
                l.existing_client_buys = existing;
            }),
            [V::ClientTrustsLspIncompatible {
                existing_client_buys: existing
            }]
        );
    }
    for existing in [ExistingClientBuys::Open, ExistingClientBuys::SpliceOrOpen] {
        assert_eq!(
            with_lsps2(|l| {
                l.client_trusts_lsp = Some(true);
                l.existing_client_buys = Some(existing);
            }),
            []
        );
    }
}

#[test]
fn bind_addresses() {
    let bind = |a: &str| {
        with_node(NodeListener {
            bind_address: Some(s(a)),
            ..Default::default()
        })
    };
    for ok in ["127.0.0.1", "0.0.0.0", "::", "::1", "2001:db8::1"] {
        assert_eq!(bind(ok), [], "{ok}");
    }
    for (bad, reason) in [
        ("localhost", IpReason::NotAnAddress),
        ("010.0.0.1", IpReason::NotAnAddress),
        ("fe80::1%eth0", IpReason::NotAnAddress),
        ("::192.0.2.1", IpReason::DottedIpv6),
        ("64:ff9b::192.0.2.1", IpReason::DottedIpv6),
        ("febf::1", IpReason::LinkLocal),
        ("::ffff:c000:201", IpReason::Ipv4Mapped),
    ] {
        assert_eq!(
            bind(bad),
            [V::InvalidIp {
                field: "node.bind_address",
                value: s(bad),
                reason
            }],
            "{bad}"
        );
    }
}

#[test]
fn node_firewall_needs_a_reachable_bind() {
    for bind in [None, Some(s("127.0.0.2")), Some(s("::1"))] {
        assert_eq!(
            with_node(NodeListener {
                bind_address: bind,
                firewall_interfaces: list(&["eth0"]),
                log_level: None,
            }),
            [V::NodeFirewallRequiresNonLoopback]
        );
    }
    assert_eq!(
        with_node(NodeListener {
            bind_address: Some(s("0.0.0.0")),
            firewall_interfaces: list(&["eth0"]),
            log_level: None,
        }),
        []
    );
}

#[test]
fn announcement_addresses() {
    let onion = format!("{}.onion:9735", "a".repeat(56));
    let v4 = "203.0.113.10:9735";
    let v6 = "[2001:db8::1]:65535";
    assert_eq!(
        routing("n", &[v4, v6, &onion, "node.example.test:1", "localhost:9"]),
        [V::TooManyDnsAnnouncements { count: 2 }]
    );
    assert_eq!(routing("n", &[v4, v6, &onion, "node.example.test:1"]), []);
    let short = "abcdefghij234567.onion:9735";
    let upper_suffix = format!("{}.ONION:9735", "a".repeat(56));
    let bad_digit = format!("{}1.onion:9735", "a".repeat(55));
    for bad in [
        "203.0.113.10",
        "203.0.113.10:0",
        "203.0.113.10:09735",
        "203.0.113.10:+9735",
        "203.0.113.10:65536",
        "999.0.0.1:9735",
        "2001:db8::1:9735",
        "[fe80::1]:9735",
        "[::ffff:c000:201]:9735",
        "[::192.0.2.1]:9735",
        "my_node:9735",
        ":9735",
        short,
        &upper_suffix,
        &bad_digit,
    ] {
        assert_eq!(
            routing("n", &[bad]),
            [V::InvalidSocketAddress { value: s(bad) }],
            "{bad}"
        );
    }
}

#[test]
fn full_lsp_announcement_needs_alias() {
    let mut config = full_config();
    config.announcement_addresses = list(&["203.0.113.10:9735"]);
    assert_eq!(
        validate(&full(Network::Signet, config.clone())),
        [V::AnnouncementRequiresAlias]
    );
    config.alias = Some(s("n"));
    assert_eq!(validate(&full(Network::Signet, config)), []);
}

#[test]
fn bitcoind_p2p() {
    let check = |p2p: BitcoindP2pConfig| {
        let mut d = private(Network::Regtest);
        d.bitcoind.p2p = Some(p2p);
        validate(&d)
    };
    assert_eq!(
        check(BitcoindP2pConfig {
            bind: list(&["0.0.0.0"]),
            firewall_interfaces: list(&["eth0"]),
            ..Default::default()
        }),
        [
            V::BitcoindP2pRequiresListen {
                field: "bitcoind.p2p.bind"
            },
            V::BitcoindP2pRequiresListen {
                field: "bitcoind.p2p.firewall_interfaces"
            },
        ]
    );
    assert_eq!(
        check(BitcoindP2pConfig {
            listen: Some(true),
            bind: list(&["127.0.0.1", "::1"]),
            firewall_interfaces: list(&["eth0"]),
            ..Default::default()
        }),
        [V::BitcoindP2pFirewallRequiresNonLoopback]
    );
    assert_eq!(
        check(BitcoindP2pConfig {
            listen: Some(true),
            firewall_interfaces: list(&["eth0"]),
            ..Default::default()
        }),
        []
    );
    assert_eq!(
        check(BitcoindP2pConfig {
            listen: Some(true),
            bind: Some(vec![]),
            ..Default::default()
        }),
        [V::EmptyList {
            field: "bitcoind.p2p.bind"
        }]
    );
}

#[test]
fn rgs_rules() {
    assert_eq!(
        with_rgs(Network::Testnet4, Some(true), list(&[&peer()])),
        [
            V::RgsUnsupportedOnTestnet4 {
                field: "wallet_backend.rgs.enable = true"
            },
            V::RgsUnsupportedOnTestnet4 {
                field: "wallet_backend.rgs.peers"
            },
        ]
    );
    assert_eq!(
        with_rgs(Network::Regtest, None, list(&[&peer()])),
        [V::RgsPeersWhileRgsOff]
    );
    assert_eq!(
        with_rgs(Network::Mutinynet, Some(false), list(&[&peer()])),
        [V::RgsPeersWhileRgsOff]
    );
    for network in [Network::Regtest, Network::Signet] {
        assert_eq!(
            with_rgs(network, Some(true), None),
            [V::RgsPeersRequiredOnNetwork { network }]
        );
        assert_eq!(with_rgs(network, Some(true), list(&[&peer()])), []);
    }
    assert_eq!(
        with_rgs(Network::Mainnet, None, Some(vec![])),
        [
            V::EmptyList {
                field: "wallet_backend.rgs.peers"
            },
            V::MainnetBackupRequired,
        ]
    );
}

#[test]
fn rgs_peer_form() {
    let id = "a".repeat(64);
    for bad in [
        format!("02{}@h:1", "A".repeat(64)),
        format!("04{id}@h:1"),
        format!("02{}@h:1", "a".repeat(63)),
        format!("02{id}@h"),
        format!("02{id}@:1"),
        format!("02{id}@h:port"),
        format!("02{id}@h,i:1"),
        format!("02{id}@h\u{b}:1"),
        format!("02{id}@h:0"),
        format!("02{id}@h:09735"),
        format!("02{id}@h:65536"),
        format!("02{id}@my_node:9735"),
        format!("02{id}@999.0.0.1:9735"),
        format!("02{id}@2001:db8::1:9735"),
        format!("02{id}"),
    ] {
        assert_eq!(
            with_rgs(Network::Mutinynet, None, list(&[&bad])),
            [V::InvalidRgsPeer { value: bad.clone() }],
            "{bad:?}"
        );
    }
    for ok in [
        format!("03{id}@192.0.2.1:65535"),
        format!("02{id}@[2001:db8::1]:9735"),
    ] {
        assert_eq!(with_rgs(Network::Mutinynet, None, list(&[&ok])), [], "{ok}");
    }
}

#[test]
fn secret_paths_are_refused_without_being_kept() {
    let hunter = "hunter2-the-secret";
    for (path, reason) in [
        (hunter.to_owned(), SecretPathReason::NotAbsolute),
        (format!("/run/{hunter}%h"), SecretPathReason::Percent),
        (
            format!("/run/{hunter}\n"),
            SecretPathReason::ControlCharacter,
        ),
        (format!("/nix/store/{hunter}"), SecretPathReason::InNixStore),
        (
            format!("//nix/./var/../store/{hunter}"),
            SecretPathReason::InNixStore,
        ),
        (
            format!("/run/../nix/store/{hunter}"),
            SecretPathReason::InNixStore,
        ),
    ] {
        let errors = with_s3(|b| b.key_file = path.clone());
        assert_eq!(
            errors,
            [V::InvalidSecretPath {
                field: "backup.s3.key_file",
                reason
            }]
        );
        let shown = format!("{errors:?} {}", errors[0]);
        assert!(!shown.contains(hunter), "{shown}");
    }
    assert_eq!(with_s3(|b| b.key_file = s("/nix/storex/key")), []);
}

#[test]
fn every_secret_path_field_is_checked() {
    let refused = |field| V::InvalidSecretPath {
        field,
        reason: SecretPathReason::NotAbsolute,
    };
    assert_eq!(
        with_s3(|b| {
            b.passphrase_file = s("x");
            b.secret_key_file = s("x");
        }),
        [
            refused("backup.encryption.passphrase_file"),
            refused("backup.s3.secret_key_file")
        ]
    );
    assert_eq!(
        with_backup(
            Network::Regtest,
            BackupConfig::Posix {
                directory: s("/mnt/backup"),
                encryption_passphrase_file: Some(s("x")),
            }
        ),
        [refused("backup.encryption.passphrase_file")]
    );
    let mut p = manual_proxy();
    if let Some(v) = &mut p.esplora {
        v.ssl_certificate = Some(s("x"));
        v.ssl_certificate_key = Some(s("x"));
    }
    assert_eq!(
        with_proxy_on(Network::Mutinynet, p),
        [
            refused("proxy.esplora.ssl_certificate"),
            refused("proxy.esplora.ssl_certificate_key")
        ]
    );
    assert_eq!(
        with_proxy(|p| set_acme(p, Some("a@example.test"), true, Some("dns"), Some("x"))),
        [refused("proxy.acme.environment_file")]
    );
}

#[test]
fn backup_directory_form() {
    for bad in [
        "mnt", "/", "/mnt/", "//mnt", "/mnt/.x", "/mnt/..", "/a b", "/a\u{b}", "/a%", "/a\"",
        "/a'", "/a\\",
    ] {
        assert_eq!(
            with_backup(Network::Regtest, posix(bad)),
            [V::InvalidDirectoryPath {
                field: "backup.directory",
                value: s(bad)
            }],
            "{bad:?}"
        );
    }
}

#[test]
fn backup_directory_must_clear_temporary_and_state_directories() {
    let forbidden = |dir: &str, cluster: &str, over: &str| {
        [V::BackupDirForbidden {
            path: s(dir),
            repository: format!("{dir}/{cluster}-regtest-postgresql"),
            overlaps: s(over),
        }]
    };
    for (dir, over) in [
        ("/tmp", "/tmp"),
        ("/var/tmp/b", "/var/tmp"),
        ("/run/b", "/run"),
        ("/var/lib/bitcoind-regtest", "/var/lib/bitcoind-regtest"),
        ("/var/lib/esplora-regtest/b", "/var/lib/esplora-regtest"),
        (
            "/var/lib/private/esplora-regtest",
            "/var/lib/private/esplora-regtest",
        ),
        ("/var/lib", "/var/lib/vss-regtest-postgresql"),
    ] {
        assert_eq!(
            with_backup(Network::Regtest, posix(dir)),
            forbidden(dir, "vss", over),
            "{dir}"
        );
    }
    for ok in [
        "/var",
        "/mnt/backup",
        "/var/lib/fulcrum-regtest",
        "/var/lib/rgs-regtest",
        "/var/lib/ldk-server-regtest",
    ] {
        assert_eq!(with_backup(Network::Regtest, posix(ok)), [], "{ok}");
    }
}

#[test]
fn backup_directory_counts_enabled_services_only() {
    let stack = |dir: &str| WalletStack {
        wallet: WalletBackendConfig {
            fulcrum_enable: true,
            rgs_enable: Some(true),
            rgs_peers: list(&[&peer()]),
        },
        backup: Some(posix(dir)),
        proxy: None,
    };
    for dir in ["/var/lib/fulcrum-regtest", "/var/lib/rgs-regtest"] {
        assert_eq!(
            validate(&wallet(Network::Regtest, stack(dir))),
            [V::BackupDirForbidden {
                path: s(dir),
                repository: format!("{dir}/vss-regtest-postgresql"),
                overlaps: s(dir),
            }]
        );
    }
    let ldk = "/var/lib/ldk-server-regtest";
    let mut config = full_config();
    config.stack.backup = Some(posix(ldk));
    assert_eq!(
        validate(&full(Network::Regtest, config)),
        [V::BackupDirForbidden {
            path: s(ldk),
            repository: format!("{ldk}/vss-regtest-postgresql"),
            overlaps: s(ldk),
        }]
    );
}

#[test]
fn s3_fields() {
    assert_eq!(with_s3(|_| {}), []);
    for bad in ["ab", "Abc", "-ab", "ab-", "a_b"] {
        assert_eq!(
            with_s3(|b| b.bucket = s(bad)),
            [V::InvalidS3Bucket { value: s(bad) }],
            "{bad}"
        );
    }
    for ok in [
        "https://s3.example.test",
        "s3.example.test:443",
        "localhost",
    ] {
        assert_eq!(with_s3(|b| b.endpoint = s(ok)), [], "{ok}");
    }
    for ok in ["192.0.2.1:9000", "[2001:db8::1]", "https://[::1]:9000"] {
        assert_eq!(
            with_s3(|b| {
                b.endpoint = s(ok);
                b.uri_style = S3UriStyle::Path;
            }),
            [],
            "{ok}"
        );
        assert_eq!(
            with_s3(|b| b.endpoint = s(ok)),
            [V::S3HostStyleConflict {
                reason: S3HostStyleReason::IpEndpoint
            }],
            "{ok}"
        );
    }
    for bad in [
        "",
        "http://s3.example.test",
        "https://https://s3.example.test",
        "s3.example.test/path",
        "s3.example.test:0",
        "s3.example.test:0443",
        "s3.example.test:+443",
        "s3.example.test:65536",
        "s3.example.test:",
        "[s3.example.test]",
        "[::1]9000",
        "user@s3.example.test",
    ] {
        assert_eq!(
            with_s3(|b| b.endpoint = s(bad)),
            [V::InvalidS3Endpoint { value: s(bad) }],
            "{bad}"
        );
    }
    assert_eq!(
        with_s3(|b| b.bucket = s("a.b")),
        [V::S3HostStyleConflict {
            reason: S3HostStyleReason::DottedBucket
        }]
    );
    assert_eq!(
        with_s3(|b| b.region = s("us east")),
        [V::InvalidS3Region {
            value: s("us east")
        }]
    );
    for bad in ["/", "a", "/a/", "/a//b", "/a b", "/a=b"] {
        assert_eq!(
            with_s3(|b| b.path_prefix = s(bad)),
            [V::InvalidS3PathPrefix { value: s(bad) }],
            "{bad}"
        );
    }
}

#[test]
fn proxy_passes() {
    assert_eq!(with_proxy(|_| {}), []);
    assert_eq!(with_proxy_on(Network::Mutinynet, manual_proxy()), []);
    assert_eq!(
        with_proxy(|p| set_acme(p, Some("a@example.test"), true, Some("dns"), None)),
        []
    );
}

#[test]
fn proxy_reachability() {
    let loopback = with_proxy(|p| {
        p.bind_addresses = None;
        p.firewall_interfaces = list(&["eth0"]);
    });
    assert_eq!(
        loopback,
        [
            V::ProxyFirewallRequiresNonLoopback,
            V::ProxyHttp01RequiresNonLoopback
        ]
    );
    assert_eq!(
        with_proxy(|p| p.http_redirect = Some(false)),
        [V::ProxyHttp01RequiresHttpRedirect]
    );
    assert_eq!(
        with_proxy(|p| p.bind_addresses = Some(vec![])),
        [
            V::EmptyList {
                field: "proxy.bind_addresses"
            },
            V::ProxyHttp01RequiresNonLoopback
        ]
    );
}

#[test]
fn proxy_acme() {
    assert_eq!(
        with_proxy(|p| set_acme(p, None, false, None, None)),
        [V::ProxyAcmeEmailRequired, V::ProxyAcmeRequiresAcceptTerms]
    );
    assert_eq!(
        with_proxy(|p| set_acme(p, Some(" \t"), true, Some("  "), None)),
        [
            V::InvalidNonEmptyStr {
                field: "proxy.acme.email"
            },
            V::InvalidDnsProvider { value: s("  ") },
        ]
    );
    assert_eq!(
        with_proxy(|p| set_acme(p, Some("a@example.test"), true, None, Some("/run/env"))),
        [V::ProxyAcmeEnvRequiresDnsProvider]
    );
}

#[test]
fn proxy_vhosts() {
    assert_eq!(with_proxy(|p| p.esplora = None), [V::ProxyNoVhosts]);
    assert_eq!(
        with_proxy(|p| p.vss = Some(VssVhostConfig {
            vhost: vhost("Esplora.Example.TEST"),
            max_request_body_size: None,
        })),
        [V::ProxyDuplicateDomain {
            domain: s("esplora.example.test")
        }]
    );
    for bad in ["", "a..b", "host.123", "a_b.test", "example.test."] {
        assert_eq!(
            with_proxy(|p| p.esplora = Some(vhost(bad))),
            [V::InvalidDnsHostname {
                field: "proxy.esplora.domain",
                value: s(bad)
            }],
            "{bad}"
        );
    }
    for size in [0, 1_073_741_825] {
        assert_eq!(
            with_proxy(|p| p.vss = Some(VssVhostConfig {
                vhost: vhost("vss.example.test"),
                max_request_body_size: Some(size),
            })),
            [V::InvalidMaxRequestBodySize { value: size }]
        );
    }
}

#[test]
fn proxy_certificates() {
    let mut p = manual_proxy();
    if let Some(v) = &mut p.esplora {
        v.ssl_certificate_key = None;
    }
    assert_eq!(
        with_proxy_on(Network::Mutinynet, p),
        [V::ProxyManualRequiresCerts {
            vhost: VhostKind::Esplora
        }]
    );
    assert_eq!(
        with_proxy(|p| {
            if let Some(v) = &mut p.esplora {
                v.ssl_certificate = Some(s("/etc/ssl/a.crt"));
            }
        }),
        [V::ProxyAcmeForbidsManualCerts {
            vhost: VhostKind::Esplora
        }]
    );
}

#[test]
fn proxy_rgs() {
    let mut p = acme_proxy();
    p.rgs = Some(vhost("rgs.example.test"));
    assert_eq!(
        with_proxy_on(Network::Testnet4, p.clone()),
        [V::ProxyRgsUnsupportedOnTestnet4]
    );
    assert_eq!(
        with_proxy_on(Network::Regtest, p.clone()),
        [V::ProxyRgsWhileRgsOff]
    );
    assert_eq!(with_proxy_on(Network::Mutinynet, p), []);
}

#[test]
fn a_closed_p2p_listener_is_warned_about() {
    let check = |listen, bind: Option<&[&str]>, interfaces: Option<&[&str]>| {
        let mut d = private(Network::Regtest);
        d.bitcoind.p2p = Some(BitcoindP2pConfig {
            listen,
            bind: bind.and_then(list),
            firewall_interfaces: interfaces.and_then(list),
            port: None,
        });
        warnings(&d)
    };
    let closed = [Warning::ClosedNonLoopback {
        field: "bitcoind.p2p",
    }];
    assert_eq!(check(Some(true), None, None), closed);
    assert_eq!(
        check(Some(true), Some(&["127.0.0.1", "0.0.0.0"]), None),
        closed
    );
    assert_eq!(check(Some(true), Some(&["127.0.0.1", "::1"]), None), []);
    assert_eq!(check(Some(true), None, Some(&["eth0"])), []);
    assert_eq!(check(None, None, None), []);
}

#[test]
fn warnings_name_closed_listeners() {
    let mut p = acme_proxy();
    let d = wallet(
        Network::Mutinynet,
        WalletStack {
            proxy: Some(p.clone()),
            ..Default::default()
        },
    );
    assert_eq!(
        warnings(&d),
        [Warning::ClosedNonLoopback {
            field: "proxy.bind_addresses"
        }]
    );
    p.firewall_interfaces = list(&["eth0"]);
    let d = wallet(
        Network::Mutinynet,
        WalletStack {
            proxy: Some(p),
            ..Default::default()
        },
    );
    assert_eq!(warnings(&d), []);
    let d = deployment(
        Network::Regtest,
        ProfileConfig::PrivateNode(PrivateNodeConfig {
            listener: NodeListener {
                bind_address: Some(s("0.0.0.0")),
                ..Default::default()
            },
            peers: Vec::new(),
        }),
    );
    assert_eq!(
        warnings(&d),
        [Warning::ClosedNonLoopback {
            field: "node.bind_address"
        }]
    );
}

#[test]
fn acme_email_form() {
    let check = |v: &str| with_proxy(|p| set_acme(p, Some(v), true, None, None));
    for ok in ["a@example.test", "a.b+c@mail.example.test"] {
        assert_eq!(check(ok), [], "{ok}");
    }
    for bad in [
        "foo",
        "123",
        "a@localhost",
        "@example.test",
        "a@",
        "a@@example.test",
        "a@b@example.test",
        "a b@example.test",
        "a\u{a0}b@example.test",
        "a@example.test ",
        "a@example..test",
        "a@192.0.2.1",
    ] {
        assert_eq!(
            check(bad),
            [V::InvalidAcmeEmail { value: s(bad) }],
            "{bad:?}"
        );
    }
}

#[test]
fn dns_provider_form() {
    let check = |v: &str| with_proxy(|p| set_acme(p, Some("a@example.test"), true, Some(v), None));
    for ok in ["cloudflare", "route53", "rfc2136", "a.b_c-d"] {
        assert_eq!(check(ok), [], "{ok}");
    }
    for bad in ["", "cloud flare", "cloudflare ", "a/b", "a=b"] {
        assert_eq!(
            check(bad),
            [V::InvalidDnsProvider { value: s(bad) }],
            "{bad:?}"
        );
    }
}

#[test]
fn single_label_domains_need_manual_tls() {
    assert_eq!(
        with_proxy(|p| p.esplora = Some(vhost("ggg"))),
        [V::AcmeDomainSingleLabel {
            field: "proxy.esplora.domain",
            value: s("ggg")
        }]
    );
    let mut p = manual_proxy();
    if let Some(v) = &mut p.esplora {
        v.domain = s("ggg");
    }
    assert_eq!(with_proxy_on(Network::Mutinynet, p), []);
}

#[test]
fn p2p_port_zero_is_refused() {
    let check = |port| {
        let mut d = private(Network::Regtest);
        d.bitcoind.p2p = Some(BitcoindP2pConfig {
            port: Some(port),
            ..Default::default()
        });
        validate(&d)
    };
    assert_eq!(check(0), [V::InvalidP2pPort { value: 0 }]);
    assert_eq!(check(1), []);
    assert_eq!(check(65535), []);
}

#[test]
fn interface_names() {
    let check = |name: &str| {
        with_node(NodeListener {
            bind_address: Some(s("0.0.0.0")),
            firewall_interfaces: list(&[name]),
            log_level: None,
        })
    };
    for ok in ["eth0", "enp1s0", "wg-a.1_2", &"a".repeat(15)] {
        assert_eq!(check(ok), [], "{ok}");
    }
    for bad in [
        "",
        ".",
        "..",
        "a b",
        "a/b",
        "10.0.0.1",
        "::1",
        &"a".repeat(16),
    ] {
        assert_eq!(
            check(bad),
            [V::InvalidInterface {
                field: "node.firewall_interfaces",
                value: s(bad)
            }],
            "{bad:?}"
        );
    }
}

#[test]
fn every_interface_field_is_checked() {
    let refused = |field| V::InvalidInterface {
        field,
        value: s("a b"),
    };
    let mut d = private(Network::Regtest);
    d.bitcoind.p2p = Some(BitcoindP2pConfig {
        listen: Some(true),
        firewall_interfaces: list(&["a b"]),
        ..Default::default()
    });
    assert_eq!(validate(&d), [refused("bitcoind.p2p.firewall_interfaces")]);
    assert_eq!(
        with_proxy(|p| p.firewall_interfaces = list(&["a b"])),
        [refused("proxy.firewall_interfaces")]
    );
}

#[test]
fn announcing_from_loopback_is_warned_about() {
    let check = |bind: Option<&str>, addresses: &[&str]| {
        let listener = NodeListener {
            bind_address: bind.map(s),
            firewall_interfaces: list(&["eth0"]),
            log_level: None,
        };
        let routing = deployment(
            Network::Signet,
            ProfileConfig::RoutingNode(RoutingNodeConfig {
                alias: s("n"),
                announcement_addresses: list(addresses),
                listener: listener.clone(),
                peers: Vec::new(),
            }),
        );
        let mut config = full_config();
        config.alias = Some(s("n"));
        config.announcement_addresses = list(addresses);
        config.listener = listener;
        [warnings(&routing), warnings(&full(Network::Signet, config))]
    };
    let warned = vec![Warning::AnnouncedOnLoopback];
    let address = ["203.0.113.10:9735"];
    for bind in [None, Some("127.0.0.1"), Some("::1")] {
        assert_eq!(check(bind, &address), [warned.clone(), warned.clone()]);
    }
    assert_eq!(check(Some("0.0.0.0"), &address), [vec![], vec![]]);
    assert_eq!(check(None, &[]), [vec![], vec![]]);
}

#[test]
fn lsps2_terms_clients_refuse_are_warned_about() {
    let check = |change: fn(&mut Lsps2Config)| {
        let mut config = full_config();
        change(&mut config.lsps2);
        warnings(&full(Network::Mutinynet, config))
    };
    let fee = |ppm, minimum, payment| Warning::Lsps2FeeReachesTwoPercent {
        opening_fee_ppm: ppm,
        min_opening_fee_msat: minimum,
        min_payment_size_msat: payment,
    };
    assert_eq!(check(|_| {}), []);
    assert_eq!(check(|l| l.opening_fee_ppm = 19_999), []);
    assert_eq!(
        check(|l| l.opening_fee_ppm = 20_000),
        [fee(20_000, 0, 1_010_102)]
    );
    assert_eq!(check(|l| l.min_opening_fee_msat = 20_202), []);
    assert_eq!(
        check(|l| l.min_opening_fee_msat = 20_203),
        [fee(10_000, 20_203, 1_010_102)]
    );
    assert_eq!(check(|l| l.min_payment_size_msat = 1_000_000), []);
    assert_eq!(
        check(|l| l.min_payment_size_msat = 999_999),
        [Warning::Lsps2SmallMinPayment {
            min_payment_size_msat: 999_999
        }]
    );
    assert_eq!(check(|l| l.inbound_splice_min_depth = Some(1)), []);
    assert_eq!(
        check(|l| l.inbound_splice_min_depth = Some(0)),
        [Warning::Lsps2ZeroSpliceDepth]
    );
}

fn node_id(byte: char) -> String {
    format!("02{}", byte.to_string().repeat(64))
}

fn peer_to(byte: char) -> Peer {
    Peer {
        uri: format!("{}@203.0.113.10:9735", node_id(byte)),
        capacity_sats: 100_000,
        announce: None,
        min_channel_sats: None,
    }
}

fn private_with(peers: Vec<Peer>) -> Deployment {
    deployment(
        Network::Regtest,
        ProfileConfig::PrivateNode(PrivateNodeConfig {
            listener: NodeListener::default(),
            peers,
        }),
    )
}

#[test]
fn a_peer_uri_is_a_node_id_and_a_socket_address() {
    assert_eq!(validate(&private_with(vec![peer_to('a')])), []);
    for uri in [
        node_id('a'),
        format!("{}@203.0.113.10", node_id('a')),
        format!("{}@203.0.113.10:0", node_id('a')),
        format!("04{}@203.0.113.10:9735", "a".repeat(64)),
        format!("02{}@203.0.113.10:9735", "A".repeat(64)),
    ] {
        let d = private_with(vec![Peer {
            uri: uri.clone(),
            ..peer_to('a')
        }]);
        assert_eq!(validate(&d), [V::InvalidPeerUri { value: uri }]);
    }
}

#[test]
fn a_node_is_listed_once() {
    let elsewhere = Peer {
        uri: format!("{}@198.51.100.1:9735", node_id('a')),
        ..peer_to('a')
    };
    let d = private_with(vec![peer_to('a'), elsewhere, peer_to('a'), peer_to('b')]);
    assert_eq!(
        validate(&d),
        [V::DuplicatePeer {
            node_id: node_id('a')
        }]
    );
}

#[test]
fn a_capacity_covers_the_peers_minimum() {
    let with = |min| {
        validate(&private_with(vec![Peer {
            min_channel_sats: Some(min),
            ..peer_to('a')
        }]))
    };
    assert_eq!(with(100_000), []);
    assert_eq!(
        with(100_001),
        [V::PeerCapacityBelowMinimum {
            node_id: node_id('a'),
            capacity_sats: 100_000,
            min_channel_sats: 100_001,
        }]
    );
}

#[test]
fn peer_sats_are_bounded_as_the_schema_types_them() {
    let d = private_with(vec![Peer {
        capacity_sats: 100_000_000_001,
        min_channel_sats: Some(999),
        ..peer_to('a')
    }]);
    assert_eq!(
        validate(&d),
        [
            V::InvalidPeerSats {
                field: "peers.capacity_sats",
                value: 100_000_000_001,
                min: 1_000,
            },
            V::InvalidPeerSats {
                field: "peers.min_channel_sats",
                value: 999,
                min: 1_000,
            },
        ]
    );
}

#[test]
fn only_a_node_with_an_alias_announces_a_channel() {
    let announced = Peer {
        announce: Some(true),
        ..peer_to('a')
    };
    let refused = |profile| {
        [V::PeerAnnounceUnannouncedNode {
            node_id: node_id('a'),
            profile,
        }]
    };
    assert_eq!(
        validate(&private_with(vec![announced.clone()])),
        refused(ProfileKind::PrivateNode)
    );
    let mut config = full_config();
    config.peers = vec![announced.clone()];
    assert_eq!(
        validate(&full(Network::Mutinynet, config.clone())),
        refused(ProfileKind::FullLsp)
    );
    config.alias = Some(s("lsp"));
    assert_eq!(validate(&full(Network::Mutinynet, config)), []);
    let routing = deployment(
        Network::Signet,
        ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: s("routing"),
            announcement_addresses: None,
            listener: NodeListener::default(),
            peers: vec![announced],
        }),
    );
    assert_eq!(validate(&routing), []);
}

#[test]
fn a_small_channel_is_warned_about() {
    let with = |capacity_sats| {
        warnings(&private_with(vec![Peer {
            capacity_sats,
            ..peer_to('a')
        }]))
    };
    assert_eq!(with(20_000), []);
    assert_eq!(
        with(19_999),
        [Warning::PeerCapacityBelowCommonMin {
            node_id: node_id('a'),
            capacity_sats: 19_999,
        }]
    );
}

fn with_metrics(metrics: MetricsConfig) -> Vec<V> {
    let mut d = private(Network::Regtest);
    d.metrics = Some(metrics);
    validate(&d)
}

fn pushing(url: &str) -> MetricsConfig {
    MetricsConfig {
        remote_write_url: Some(url.to_owned()),
        ..MetricsConfig::default()
    }
}

#[test]
fn holds_the_remote_write_url_to_the_modules_pattern() {
    for url in ["http://h", "https://h:8428/api/v1/write", "https://h/a@b"] {
        assert_eq!(with_metrics(pushing(url)), [], "{url}");
    }
    for url in [
        "h",
        "ftp://h",
        "https://",
        "https:///write",
        "https://u:p@h",
        "https://h,https://i",
        "https://h/a,b",
        "https://h/a b",
        "https://h\n",
    ] {
        assert_eq!(
            with_metrics(pushing(url)),
            [V::InvalidRemoteWriteUrl],
            "{url}"
        );
    }
}

#[test]
fn holds_metrics_quantities_and_labels() {
    let mut m = pushing("https://h");
    m.scrape_interval = Some("05s".to_owned());
    m.max_disk_usage_per_url = Some("5mb".to_owned());
    m.external_labels = [("1a".to_owned(), "x\u{7f}".to_owned())].into();
    assert_eq!(
        with_metrics(m),
        [
            V::InvalidScrapeInterval {
                value: "05s".to_owned()
            },
            V::InvalidDiskUsage {
                value: "5mb".to_owned()
            },
            V::InvalidLabelName {
                name: "1a".to_owned()
            },
            V::InvalidLabelValue {
                name: "1a".to_owned()
            },
        ]
    );
}

#[test]
fn refuses_remote_write_keys_without_a_url() {
    let m = MetricsConfig {
        remote_write_bearer_token_file: Some("/run/secrets/t".to_owned()),
        scrape_interval: Some("1m".to_owned()),
        max_disk_usage_per_url: Some("1GB".to_owned()),
        external_labels: [("a".to_owned(), "b".to_owned())].into(),
        ..MetricsConfig::default()
    };
    let fields = [
        "metrics.remote_write_bearer_token_file",
        "metrics.scrape_interval",
        "metrics.max_disk_usage_per_url",
        "metrics.external_labels",
    ];
    assert_eq!(
        with_metrics(m),
        fields.map(|field| V::MetricsRequiresRemoteWrite { field })
    );
    assert_eq!(with_metrics(MetricsConfig::default()), []);
}
