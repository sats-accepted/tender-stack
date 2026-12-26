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

/// Profile, network, host name, hardening, txindex, db cache, P2P.
const fn common<'a>(profile: &'a str, network: &'a str) -> [&'a str; 7] {
    [profile, network, "", "", "", "", ""]
}

fn script<'a>(head: &[&'a str], rest: &[&'a str]) -> Vec<&'a str> {
    [head, rest].concat()
}

const PRIVATE: [&str; 3] = ["", "", "y"];

#[test]
fn private_node() {
    let (d, out) = accepted(&script(&common("1", "regtest"), &PRIVATE));
    assert_eq!(
        d,
        Deployment {
            network: Network::Regtest,
            ..draft(ProfileKind::PrivateNode)
        }
    );
    for absent in ["alias", "LSPS2 terms", "Fulcrum", "TLS proxy", "backups"] {
        assert!(!out.contains(absent), "{absent}: {out}");
    }
}

#[test]
fn routing_node_with_p2p() {
    let (d, out) = accepted(&[
        "routing-node",
        "mutinynet",
        "node",
        "n",
        "y",
        "450",
        "y",
        "",
        "",
        "",
        "my-node",
        "203.0.113.10:9735",
        "0.0.0.0",
        "eth0",
        "Debug",
        "y",
    ]);
    assert!(
        out.contains("Bitcoin Core listens on every interface"),
        "{out}"
    );
    assert_eq!(
        d.host,
        HostConfig {
            hostname: Some("node".into()),
            hardened: false
        }
    );
    assert_eq!(
        d.profile,
        ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: "my-node".into(),
            announcement_addresses: Some(vec!["203.0.113.10:9735".into()]),
            listener: NodeListener {
                bind_address: Some("0.0.0.0".into()),
                firewall_interfaces: Some(vec!["eth0".into()]),
                log_level: Some(LogLevel::Debug),
            },
        })
    );
}

#[test]
fn wallet_backend_with_s3_and_manual_tls() {
    let (d, out) = accepted(&script(
        &common("3", "mainnet"),
        &[
            "y",
            "",
            "",
            "s3",
            "my.bucket",
            "s3.example.com",
            "us-east-1",
            "",
            "/node",
            "/run/secrets/key",
            "/run/secrets/secret",
            "/run/secrets/passphrase",
            "y",
            "vss.example.com",
            "",
            "",
            "",
            "manual",
            "/run/secrets/cert",
            "/run/secrets/cert-key",
            "",
            "",
            "y",
        ],
    ));
    assert!(out.contains("S3 URI style, host or path [path]"), "{out}");
    let stack = d.profile.wallet_stack().expect("a stack");
    assert!(stack.wallet.fulcrum_enable);
    assert!(matches!(&stack.backup, Some(BackupConfig::S3(s)) if s.uri_style == S3UriStyle::Path));
    let proxy = stack.proxy.as_ref().expect("a proxy");
    assert_eq!(proxy.tls, ProxyTls::Manual);
    assert_eq!(
        proxy
            .vss
            .as_ref()
            .map(|v| v.vhost.ssl_certificate.as_deref()),
        Some(Some("/run/secrets/cert"))
    );
}

#[test]
fn full_lsp_with_advanced_terms_posix_and_acme() {
    let (d, _) = accepted(&script(
        &common("4", "mutinynet"),
        &[
            "",
            "",
            "",
            "n",
            "100",
            "0",
            "1000",
            "2000",
            "0",
            "y",
            "y",
            "144",
            "",
            "open",
            "y",
            "y",
            "6",
            "",
            "",
            "",
            "posix",
            "/mnt/backup",
            "y",
            "/run/secrets/passphrase",
            "y",
            "",
            "",
            "esplora.example.com",
            "",
            "",
            "admin@example.com",
            "y",
            "",
            "0.0.0.0",
            "eth0",
            "y",
        ],
    ));
    let ProfileConfig::FullLsp(full) = &d.profile else {
        panic!("{d:?}");
    };
    assert_eq!(full.lsps2.opening_fee_ppm, 100);
    assert_eq!(full.lsps2.max_payment_size_msat, 2000);
    assert_eq!(full.lsps2.client_trusts_lsp, Some(true));
    assert_eq!(full.lsps2.disable_client_reserve, Some(false));
    assert!(full.lsps2.advertise_service);
    let proxy = full.stack.proxy.as_ref().expect("a proxy");
    assert_eq!(proxy.firewall_interfaces, Some(vec!["eth0".to_owned()]));
}

#[test]
fn an_invalid_answer_is_asked_again() {
    let (d, out) = accepted(&[
        "9",
        "1",
        "mainnet",
        "moon",
        "regtest",
        "bad_name",
        "",
        "maybe",
        "",
        "",
        "3",
        "",
        "",
        "localhost",
        "",
        "",
        "y",
    ]);
    for message in [
        "expected 1 to 4 or a profile name",
        "network mainnet is not offered",
        "expected a network name",
        "host.hostname \"bad_name\"",
        "answer y or n",
        "bitcoind.db_cache 3",
        "node.bind_address \"localhost\"",
    ] {
        assert!(out.contains(message), "{message}: {out}");
    }
    assert_eq!(d.network, Network::Regtest);
    assert_eq!(d.bitcoind.db_cache, None);
}

#[test]
fn a_refused_secret_path_is_not_echoed() {
    let answers = script(
        &common("wallet-backend", "regtest"),
        &["", "", "posix", "/mnt/backup", "y", "hunter2"],
    );
    let (result, out) = run(&answers, None);
    assert!(matches!(result, Err(PromptError::Eof { .. })));
    assert!(out.contains("must be an absolute path"), "{out}");
    assert!(!out.contains("hunter2"), "{out}");
}

#[test]
fn input_that_ends_early_aborts_at_every_question() {
    let answers = script(&common("1", "regtest"), &PRIVATE);
    for length in 0..answers.len() {
        let (result, _) = run(&answers[..length], None);
        assert!(
            matches!(result, Err(PromptError::Eof { .. })),
            "after {length}: {result:?}"
        );
    }
}

#[test]
fn the_summary_must_be_confirmed() {
    let answers = script(&common("1", "regtest"), &["", "", ""]);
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

    let answers = script(
        &["1", "regtest", "downgrade"],
        &[&common("", "")[2..], &PRIVATE].concat(),
    );
    let (result, out) = run(&answers, Some(&existing));
    assert_eq!(result.expect(&out).1, Downgrade::Allow);
}
