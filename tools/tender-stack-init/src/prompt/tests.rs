use super::*;
use crate::detect::{ExistingNetwork, ExistingProfile};

type Answered = (Result<(Deployment, Downgrade)>, String);

fn run(answers: &[&str], existing: Option<&ExistingDeployment>) -> Answered {
    let input: String = answers.iter().map(|a| format!("{a}\n")).collect();
    let mut out = Vec::new();
    let result = questionnaire(input.as_bytes(), &mut out, existing, Downgrade::Refuse);
    (result, String::from_utf8(out).expect("UTF-8"))
}

fn accepted(answers: &[&str]) -> (Deployment, String) {
    match run(answers, None) {
        (Ok((d, downgrade)), out) => {
            assert_eq!(downgrade, Downgrade::Refuse);
            assert_eq!(validate(&d), []);
            assert!(out.contains(&render(&d)), "{out}");
            (d, out)
        }
        (Err(e), out) => panic!("{e}\n{out}"),
    }
}

/// Also pins that the script is consumed exactly.
fn exact(answers: &[&str]) -> (Deployment, String) {
    for length in 0..answers.len() {
        let (result, out) = run(&answers[..length], None);
        assert!(
            matches!(result, Err(PromptError::Eof { .. })),
            "after {length}: {result:?}\n{out}"
        );
    }
    accepted(answers)
}

fn script<'a>(parts: &[&[&'a str]]) -> Vec<&'a str> {
    parts.concat()
}

fn contains_all(out: &str, needles: &[&str]) {
    for needle in needles {
        assert!(out.contains(needle), "{needle}: {out}");
    }
}

fn headers(out: &str) -> Vec<&str> {
    out.lines()
        .filter(|l| l.starts_with('[') && l.contains("/"))
        .collect()
}

/// Profile, network, host name.
const fn head<'a>(profile: &'a str, network: &'a str) -> [&'a str; 3] {
    [profile, network, ""]
}

/// Advanced tuning declined, then Enter on the final confirmation.
const DONE: [&str; 2] = ["", ""];

fn wallet(network: &'static str) -> Vec<&'static str> {
    let services: &[&str] = match network {
        "mainnet" => &["", "", "", "posix", "/mnt/backup", ""],
        "mutinynet" => &["", "", "", ""],
        "testnet4" => &["", ""],
        _ => &["", "", ""],
    };
    script(&[&head("wallet-backend", network), services])
}

const ACME: [&str; 5] = ["y", "", "admin@example.com", "y", ""];
const MANUAL: [&str; 2] = ["y", "manual"];

#[test]
fn private_node_short_path() {
    let (d, out) = exact(&script(&[&head("1", "regtest"), &DONE]));
    assert_eq!(
        d,
        Deployment {
            network: Network::Regtest,
            ..draft(ProfileKind::PrivateNode)
        }
    );
    assert_eq!(
        headers(&out),
        [
            "[1/4] Network",
            "[2/4] Host",
            "[3/4] Advanced tuning",
            "[4/4] Review"
        ]
    );
    contains_all(
        &out,
        &[
            "Network (mutinynet, testnet4, signet, regtest) [mutinynet]",
            "Customize advanced host/network tuning [y/N]",
            "Write this deployment [Y/n]",
        ],
    );
    for absent in [
        "mainnet",
        "alias",
        "LSPS2",
        "Fulcrum",
        "TLS proxy",
        "Database backups",
        "Harden",
        "transaction index",
        "listen address",
        "log level",
    ] {
        let asked = &out[out.find("[1/4]").expect(&out)..];
        assert!(!asked.contains(absent), "{absent}: {out}");
    }
}

#[test]
fn routing_node_short_path() {
    let (d, out) = exact(&script(&[&head("2", ""), &["my-node"], &DONE]));
    assert_eq!(d.network, Network::Mutinynet);
    assert_eq!(headers(&out).last(), Some(&"[5/5] Review"));
    assert!(!out.contains("Announcement"), "{out}");
}

#[test]
fn wallet_backend_short_path() {
    let (d, out) = exact(&script(&[&wallet("mainnet"), &[""], &DONE]));
    assert_eq!(d.network, Network::Mainnet);
    assert_eq!(d.host, HostConfig::default());
    assert_eq!(headers(&out).last(), Some(&"[7/7] Review"));
    contains_all(
        &out,
        &[
            "Network (mainnet, mutinynet,",
            "[3/7] Wallet services",
            "[5/7] TLS proxy",
            "Database backups (required on mainnet): posix, s3, or none (disposable setups only)",
            "never keys_mnemonic or Lightning channel state",
            "services stay on loopback",
        ],
    );
}

#[test]
fn mainnet_backups_reject_blank_default_and_require_confirmation_for_none() {
    let (d, out) = exact(&script(&[
        &head("wallet-backend", "mainnet"),
        &["", "", "", "", "none", "n", "none", "y"],
        &[""],
        &DONE,
    ]));
    assert_eq!(
        d.profile.wallet_stack().and_then(|s| s.backup.as_ref()),
        Some(&BackupConfig::AcknowledgedNone)
    );
    contains_all(
        &out,
        &[
            "backups are required on mainnet",
            "losing a mainnet VSS database loses every client's encrypted Lightning state",
            "Continue without backups for a disposable test setup [y/N]",
            "acknowledge_no_backup = true",
        ],
    );
}

#[test]
fn full_lsp_short_path_without_an_alias_skips_advertising() {
    let (d, out) = exact(&script(&[
        &head("4", ""),
        &["", "", "", "", "", "", "", ""],
        &DONE,
    ]));
    assert_eq!(
        d,
        Deployment {
            network: Network::Mutinynet,
            ..draft(ProfileKind::FullLsp)
        }
    );
    assert_eq!(headers(&out).last(), Some(&"[9/9] Review"));
    contains_all(
        &out,
        &[
            "stay private for good: BOLT #2",
            "opening fee 10000 ppm (1%), at least 0 msat (0 sat)",
            "payments 1010102 msat (1010.102 sat) to 250000000 msat (250000 sat)",
            "over-provisioning 1000000 ppm (100%)",
        ],
    );
    assert!(!out.contains("Advertise"), "{out}");
}

#[test]
fn an_alias_is_offered_the_advertisement() {
    let (d, _) = exact(&script(&[
        &head("4", ""),
        &["my-lsp", "", "y", "", "", "", "", "", ""],
        &DONE,
    ]));
    let ProfileConfig::FullLsp(full) = d.profile else {
        panic!("{d:?}");
    };
    assert!(full.lsps2.advertise_service);
}

#[test]
fn routing_node_with_every_advanced_key() {
    let (d, out) = exact(&script(&[
        &["routing-node", "MutinyNet", "node", "my-node", "y"],
        &["n", "y", "450", "y", "0", "", "", "bad/name", "enp1s0"],
        &[
            "203.0.113.10:39735",
            "0.0.0.0",
            "10.0.0.1",
            "eth0",
            "debug",
            "",
        ],
    ]));
    contains_all(
        &out,
        &[
            "Bitcoin Core listens on every interface",
            "bitcoind.p2p.port 0",
            "bitcoind.p2p.firewall_interfaces \"bad/name\"",
            "node.firewall_interfaces \"10.0.0.1\"",
            "such as node.example.com:39735",
            "such as eth0 or enp1s0",
        ],
    );
    assert_eq!(
        d.host,
        HostConfig {
            hostname: Some("node".into()),
            hardened: false
        }
    );
    assert_eq!(d.bitcoind.db_cache, Some(450));
    assert_eq!(
        d.profile,
        ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: "my-node".into(),
            announcement_addresses: Some(vec!["203.0.113.10:39735".into()]),
            listener: NodeListener {
                bind_address: Some("0.0.0.0".into()),
                firewall_interfaces: Some(vec!["eth0".into()]),
                log_level: Some(LogLevel::Debug),
            },
            peers: Vec::new(),
        })
    );
}

#[test]
fn announcing_on_loopback_is_warned_before_confirmation() {
    let (_, out) = exact(&script(&[
        &head("2", ""),
        &[
            "my-node",
            "y",
            "",
            "",
            "",
            "",
            "203.0.113.10:39735",
            "",
            "",
            "",
        ],
    ]));
    let warning = out
        .find("warning: node.announcement_addresses")
        .expect(&out);
    assert!(warning < out.find("Write this deployment").expect(&out));
}

#[test]
fn private_node_advanced_has_no_announcements() {
    let (d, out) = exact(&script(&[
        &head("1", "regtest"),
        &["y", "", "", "", "", "", "INFO", ""],
    ]));
    assert!(!out.contains("Announcement"), "{out}");
    let ProfileConfig::PrivateNode(n) = d.profile else {
        panic!("{d:?}");
    };
    assert_eq!(n.listener.log_level, Some(LogLevel::Info));
}

#[test]
fn wallet_backend_advanced_reaches_the_proxy() {
    let (d, out) = exact(&script(&[
        &wallet("mutinynet"),
        &MANUAL,
        &["vss.example.com", "", ""],
        &["/run/secrets/cert", "/run/secrets/cert-key", "0.0.0.0", ""],
        &["y", "", "", "", "", "eth0", "1048576", ""],
    ]));
    assert!(
        out.contains("Largest VSS request body in bytes (blank for 16777216, 16 MiB)"),
        "{out}"
    );
    let proxy = d.profile.wallet_stack().and_then(|s| s.proxy.as_ref());
    let proxy = proxy.expect(&out);
    assert_eq!(proxy.firewall_interfaces, Some(vec!["eth0".to_owned()]));
    let size = proxy.vss.as_ref().and_then(|v| v.max_request_body_size);
    assert_eq!(size, Some(1_048_576));
}

#[test]
fn full_lsp_custom_terms_keep_the_preset_on_enter() {
    let (d, out) = exact(&script(&[
        &head("4", ""),
        &["", "n", "25000", "", "", "", ""],
        &["y", "144", "", "OPEN", "y", "y", "0"],
        &["", "", "", "", ""],
        &DONE,
    ]));
    let ProfileConfig::FullLsp(full) = d.profile else {
        panic!("{d:?}");
    };
    assert_eq!(
        full.lsps2,
        Lsps2Config {
            opening_fee_ppm: 25_000,
            min_channel_lifetime: Some(144),
            existing_client_buys: Some(ExistingClientBuys::Open),
            client_trusts_lsp: Some(true),
            disable_client_reserve: Some(false),
            inbound_splice_min_depth: Some(0),
            ..Lsps2Config::default_preset()
        }
    );
    contains_all(
        &out,
        &[
            "Opening fee in ppm [10000, 1%]",
            "Minimum opening fee in msat [0, 0 sat]",
            "Maximum payment size in msat [250000000, 250000 sat]",
            "warning: lsps2 opening fee reaches 2%",
            "warning: lsps2.inbound_splice_min_depth = 0",
        ],
    );
}

#[test]
fn a_minimum_above_the_kept_maximum_asks_the_maximum_again() {
    let (_, out) = exact(&script(&[
        &head("4", ""),
        &["", "n", "", "", "300000000", "", "400000000", ""],
        &[""],
        &["", "", "", "", ""],
        &DONE,
    ]));
    assert!(
        out.contains("is above max_payment_size_msat 250000000"),
        "{out}"
    );
}

#[test]
fn rgs_without_peers_can_be_turned_back_off() {
    for back_out in ["", "cancel"] {
        let (d, out) = exact(&script(&[
            &head("3", "regtest"),
            &["", "y", "nonsense", back_out, "", ""],
            &DONE,
        ]));
        let stack = d.profile.wallet_stack().expect("a stack");
        assert_eq!(stack.wallet, WalletBackendConfig::default());
        contains_all(
            &out,
            &["wallet_backend.rgs.peers \"nonsense\"", "RGS left off"],
        );
    }
}

#[test]
fn separators_alone_are_not_rgs_peers() {
    for network in ["regtest", "signet"] {
        let (_, out) = exact(&script(&[
            &head("3", network),
            &["", "y", " , ", "", "", ""],
            &DONE,
        ]));
        let refused = out.find("has no public peers").expect(&out);
        assert!(refused < out.find("[4/7] Backups").expect(&out), "{out}");
    }
}

#[test]
fn a_proxy_without_domains_can_be_dropped() {
    let (d, out) = exact(&script(&[
        &wallet("testnet4"),
        &ACME,
        &["", "", "n", "", "", ""],
        &DONE,
    ]));
    assert_eq!(d.profile.wallet_stack().expect("a stack").proxy, None);
    assert_eq!(out.matches("No domain given").count(), 2, "{out}");
    assert!(out.contains("no TLS proxy"), "{out}");
}

#[test]
fn tls_can_cancel_the_proxy() {
    let (d, _) = exact(&script(&[&wallet("testnet4"), &["y", "cancel"], &DONE]));
    assert_eq!(d.profile.wallet_stack().expect("a stack").proxy, None);
}

#[test]
fn http01_defaults_to_every_interface() {
    let (d, out) = exact(&script(&[
        &wallet("testnet4"),
        &ACME,
        &["", "esplora.example.com", "127.0.0.1", ""],
        &DONE,
    ]));
    contains_all(
        &out,
        &[
            "[0.0.0.0]",
            "ACME HTTP-01 needs a non-loopback",
            "warning: proxy.bind_addresses listens beyond loopback",
        ],
    );
    let proxy = d.profile.wallet_stack().and_then(|s| s.proxy.as_ref());
    assert_eq!(
        proxy.and_then(|p| p.bind_addresses.clone()),
        Some(vec!["0.0.0.0".to_owned()])
    );
}

#[test]
fn http01_can_switch_to_dns01_or_drop_the_proxy() {
    let (d, _) = exact(&script(&[
        &wallet("testnet4"),
        &ACME,
        &["", "esplora.example.com", "dns", "cloudflare", "", "", ""],
        &DONE,
    ]));
    let proxy = d.profile.wallet_stack().and_then(|s| s.proxy.as_ref());
    let proxy = proxy.expect("a proxy");
    assert_eq!(proxy.bind_addresses, None);
    assert!(matches!(
        &proxy.tls,
        ProxyTls::Acme { dns_provider: Some(p), .. } if p == "cloudflare"
    ));

    let (d, _) = exact(&script(&[
        &wallet("testnet4"),
        &ACME,
        &["", "esplora.example.com", "cancel"],
        &DONE,
    ]));
    assert_eq!(d.profile.wallet_stack().expect("a stack").proxy, None);
}

#[test]
fn acme_answers_are_asked_again_at_once() {
    let (_, out) = exact(&script(&[
        &wallet("testnet4"),
        &[
            "y",
            "",
            "foo",
            "admin@example.com",
            "y",
            "no good",
            "route53",
            "",
        ],
        &["vss", "vss.example.com", "", "", ""],
        &DONE,
    ]));
    let email = out.find("proxy.acme.email \"foo\"").expect(&out);
    let terms = out.find("Accept the certificate").expect(&out);
    let provider = out.find("proxy.acme.dns_provider \"no good\"").expect(&out);
    let domain = out
        .find("proxy.vss.domain \"vss\" is a single label")
        .expect(&out);
    assert!(email < terms && provider < domain, "{out}");
    assert!(out.contains("KEY=VALUE"), "{out}");
}

#[test]
fn declining_the_terms_keeps_the_email() {
    let (d, out) = exact(&script(&[
        &wallet("testnet4"),
        &[
            "y",
            "",
            "admin@example.com",
            "n",
            "acme",
            "",
            "y",
            "cloudflare",
            "",
        ],
        &["", "esplora.example.com", "", ""],
        &DONE,
    ]));
    assert!(
        out.contains("ACME account email [admin@example.com]"),
        "{out}"
    );
    let proxy = d.profile.wallet_stack().and_then(|s| s.proxy.as_ref());
    assert!(matches!(
        proxy.map(|p| &p.tls),
        Some(ProxyTls::Acme { email: Some(e), .. }) if e == "admin@example.com"
    ));
}

const S3: [&str; 8] = [
    "my.bucket",
    "s3.example.com",
    "us-east-1",
    "",
    "/node",
    "/run/secrets/key",
    "/run/secrets/secret",
    "/run/secrets/passphrase",
];

#[test]
fn s3_is_explained_and_can_be_cancelled_at_every_question() {
    let (d, out) = exact(&script(&[
        &head("3", "testnet4"),
        &["", "S3"],
        &S3,
        &[""],
        &DONE,
    ]));
    assert!(matches!(
        &d.profile.wallet_stack().expect("a stack").backup,
        Some(BackupConfig::S3(s)) if s.uri_style == S3UriStyle::Path
    ));
    contains_all(
        &out,
        &[
            "need three files on the target host",
            "S3 URI style, host or path [path]",
            "such as /run/secrets/name",
        ],
    );

    for given in 0..S3.len() {
        let (d, _) = exact(&script(&[
            &head("3", "testnet4"),
            &["", "s3"],
            &S3[..given],
            &["cancel", "none", ""],
            &DONE,
        ]));
        let stack = d.profile.wallet_stack().expect("a stack");
        assert_eq!(stack.backup, None, "after {given}");
    }
}

#[test]
fn manual_certificates_take_a_single_label() {
    let (d, _) = exact(&script(&[
        &wallet("testnet4"),
        &MANUAL,
        &[
            "",
            "esplora",
            "/run/secrets/cert",
            "/run/secrets/key",
            "",
            "",
        ],
        &DONE,
    ]));
    assert!(d.profile.wallet_stack().expect("a stack").proxy.is_some());
}

#[test]
fn an_invalid_answer_is_asked_again() {
    let (d, out) = exact(&[
        "9",
        "PRIVATE-NODE",
        "mainnet",
        "moon",
        "regtest",
        "bad_name",
        "",
        "maybe",
        "y",
        "",
        "",
        "3",
        "",
        "",
        "localhost",
        "",
        "",
        "",
    ]);
    contains_all(
        &out,
        &[
            "expected 1 to 4 or a profile name",
            "network mainnet is not offered",
            "expected a network name",
            "host.hostname \"bad_name\"",
            "answer y or n",
            "bitcoind.db_cache 3",
            "node.bind_address \"localhost\"",
        ],
    );
    assert_eq!(d.network, Network::Regtest);
    assert_eq!(d.bitcoind.db_cache, None);
}

#[test]
fn a_refused_secret_path_is_not_echoed() {
    let answers = script(&[
        &head("wallet-backend", "regtest"),
        &["", "", "posix", "/mnt/backup", "y", "hunter2"],
    ]);
    let (result, out) = run(&answers, None);
    assert!(matches!(result, Err(PromptError::Eof { .. })));
    assert!(out.contains("must be an absolute path"), "{out}");
    assert!(!out.contains("hunter2"), "{out}");
}

#[test]
fn the_summary_can_be_declined() {
    let answers = script(&[&head("1", "regtest"), &["", "n"]]);
    assert!(matches!(
        run(&answers, None).0,
        Err(PromptError::SummaryDeclined)
    ));
}

#[test]
fn a_fork_downgrade_must_be_typed_out() {
    let existing = ExistingDeployment {
        profile: ExistingProfile::Known(ProfileKind::FullLsp),
        network: ExistingNetwork::Known(Network::Regtest),
    };
    let (result, out) = run(&["1", "regtest", "y"], Some(&existing));
    assert!(matches!(result, Err(PromptError::ForkDowngradeDeclined)));
    assert!(out.contains("untested and unsafe"), "{out}");
    assert!(
        out.contains("closing all channels, confirming no pending closure balances remain, sweeping on-chain funds, stopping ldk-server, and moving /var/lib/ldk-server-<network> aside"),
        "{out}"
    );
    assert!(
        out.contains("moving it with open channels can lose funds"),
        "{out}"
    );

    let answers = script(&[&["1", "regtest", "downgrade", ""], &DONE]);
    let (result, out) = run(&answers, Some(&existing));
    assert_eq!(result.expect(&out).1, Downgrade::Allow);
}
