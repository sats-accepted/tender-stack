use super::*;
use CliError as E;

fn run(args: &[&str]) -> Result<Command, E> {
    parse(args.iter().map(OsString::from))
}

fn generate(args: &[&str]) -> Result<Deployment, E> {
    let mut all = vec!["--non-interactive", "--toml-only", "-"];
    all.extend(args);
    run(&all).map(|c| match c {
        Command::Write {
            source: Source::Flags(deployment),
            ..
        } => *deployment,
        other => panic!("{other:?}"),
    })
}

fn on<'a>(profile: &'a str, rest: &[&'a str]) -> Result<Deployment, E> {
    let mut all = vec!["--profile", profile, "--network", "mutinynet"];
    if profile == "routing-node" {
        all.extend(["--alias", "n"]);
    }
    if profile == "full-lsp" {
        all.extend(["--lsps2-preset", "default"]);
    }
    all.extend(rest);
    generate(&all)
}

fn stack(d: &Deployment) -> &WalletStack {
    d.profile.wallet_stack().expect("a wallet stack")
}

fn full(d: Deployment) -> FullLspConfig {
    match d.profile {
        ProfileConfig::FullLsp(f) => f,
        other => panic!("{other:?}"),
    }
}

#[test]
fn output_target() {
    let output = |args: &[&str]| {
        let mut all = args.to_vec();
        all.extend(["--profile", "private-node", "--network", "regtest"]);
        match run(&all) {
            Ok(Command::Write { target, .. }) => target,
            other => panic!("{other:?}"),
        }
    };
    let file = |p: &str| Target::File {
        path: PathBuf::from(p),
        overwrite: Overwrite::Refuse,
    };
    assert_eq!(
        output(&["--non-interactive", "--toml-only"]),
        file("tender-stack.toml")
    );
    assert_eq!(
        output(&["--toml-only", "--non-interactive"]),
        file("tender-stack.toml")
    );
    assert_eq!(
        output(&["--non-interactive", "--toml-only", "-"]),
        Target::Stdout
    );
    assert_eq!(
        output(&["--non-interactive", "--toml-only", "a.toml"]),
        file("a.toml")
    );
    assert_eq!(
        output(&["--non-interactive", "--toml-only=b.toml"]),
        file("b.toml")
    );
}

#[test]
fn modes() {
    assert_eq!(run(&["--help"]), Ok(Command::Help));
    assert_eq!(run(&["--version"]), Ok(Command::Version));
    for flag in ["--help", "--version"] {
        assert_eq!(
            run(&[&format!("{flag}=foo")]),
            Err(E::UnexpectedValue { flag })
        );
    }
    assert_eq!(run(&[]), Err(E::MissingTarget));
    assert_eq!(run(&[""]), Err(E::MissingTarget));
    let asks = |target| {
        Ok(Command::Write {
            source: Source::Questions,
            target,
            downgrade: Downgrade::Refuse,
        })
    };
    let repository = |overwrite, git| Target::Repository {
        dir: PathBuf::from("somewhere"),
        overwrite,
        git,
    };
    assert_eq!(
        run(&["somewhere"]),
        asks(repository(Overwrite::Refuse, Git::Stage))
    );
    assert_eq!(
        run(&["--force", "somewhere", "--no-git"]),
        asks(repository(Overwrite::Force, Git::Skip))
    );
    assert_eq!(
        run(&["somewhere", "--profile", "full-lsp"]),
        Err(E::FlagRequires {
            flag: "--profile",
            requires: "--non-interactive"
        })
    );
    assert_eq!(
        run(&["somewhere", "--allow-fork-downgrade"]),
        Err(E::FlagRequires {
            flag: "--allow-fork-downgrade",
            requires: "--force"
        })
    );
    assert!(matches!(
        run(&["somewhere", "--force", "--allow-fork-downgrade"]),
        Ok(Command::Write {
            downgrade: Downgrade::Allow,
            ..
        })
    ));
    assert_eq!(
        run(&["--toml-only", "--no-git"]),
        Err(E::ConflictingFlags {
            first: "--no-git",
            second: "--toml-only"
        })
    );
    assert_eq!(
        run(&["--toml-only", "-", "--force"]),
        Err(E::ConflictingFlags {
            first: "--force",
            second: "--toml-only -"
        })
    );
    assert_eq!(
        run(&["somewhere", "--toml-only", "-"]),
        Err(E::ConflictingFlags {
            first: "[dir]",
            second: "--toml-only"
        })
    );
    assert_eq!(
        run(&["--toml-only="]),
        Err(E::MissingValue {
            flag: "--toml-only"
        })
    );
}

#[test]
fn every_flag_reaches_the_model() {
    let d = on(
        "full-lsp",
        &[
            "--hostname=node",
            "--no-hardened",
            "--bitcoind-txindex",
            "--bitcoind-db-cache",
            "512",
            "--bitcoind-p2p-listen",
            "--bitcoind-p2p-port",
            "1234",
            "--bitcoind-p2p-bind",
            "0.0.0.0",
            "--bitcoind-p2p-bind=::",
            "--bitcoind-p2p-firewall-interface",
            "eth0",
            "--alias",
            "lsp",
            "--announcement-address",
            "a.example.test:1",
            "--announcement-address",
            "203.0.113.10:2",
            "--node-bind",
            "0.0.0.0",
            "--node-firewall-interface",
            "eth1",
            "--node-log-level",
            "Trace",
            "--lsps2-advertise",
            "--lsps2-min-channel-lifetime",
            "5",
            "--lsps2-max-client-to-self-delay",
            "6",
            "--lsps2-client-trusts-lsp",
            "--lsps2-keep-client-reserve",
            "--lsps2-existing-client-buys",
            "open",
            "--lsps2-inbound-splice-min-depth",
            "7",
            "--fulcrum",
            "--rgs",
            "--rgs-peer",
            "p1",
            "--rgs-peer",
            "p2",
            "--backup-posix",
            "/mnt/b",
            "--backup-passphrase-file",
            "/run/p",
            "--proxy-bind",
            "0.0.0.0",
            "--proxy-firewall-interface",
            "eth2",
            "--no-proxy-http-redirect",
            "--proxy-acme-email",
            "a@example.test",
            "--proxy-acme-accept-terms",
            "--proxy-acme-dns-provider",
            "dns",
            "--proxy-acme-env-file",
            "/run/env",
            "--proxy-vss-domain",
            "v.test",
            "--proxy-vss-max-body-size",
            "8",
            "--proxy-esplora-domain",
            "e.test",
            "--proxy-rgs-domain",
            "r.test",
        ],
    )
    .expect("parses");
    let strings = |v: &[&str]| Some(v.iter().map(|x| x.to_string()).collect::<Vec<_>>());
    let vhost = |domain: &str| VhostConfig {
        domain: domain.into(),
        ssl_certificate: None,
        ssl_certificate_key: None,
    };
    assert_eq!(
        d,
        Deployment {
            network: Network::Mutinynet,
            host: HostConfig {
                hostname: Some("node".into()),
                hardened: false
            },
            metrics: None,
            bitcoind: BitcoindConfig {
                txindex: Some(true),
                db_cache: Some(512),
                p2p: Some(BitcoindP2pConfig {
                    listen: Some(true),
                    port: Some(1234),
                    bind: strings(&["0.0.0.0", "::"]),
                    firewall_interfaces: strings(&["eth0"]),
                }),
            },
            profile: ProfileConfig::FullLsp(FullLspConfig {
                alias: Some("lsp".into()),
                announcement_addresses: strings(&["a.example.test:1", "203.0.113.10:2"]),
                listener: NodeListener {
                    bind_address: Some("0.0.0.0".into()),
                    firewall_interfaces: strings(&["eth1"]),
                    log_level: Some(LogLevel::Trace),
                },
                lsps2: Lsps2Config {
                    advertise_service: true,
                    min_channel_lifetime: Some(5),
                    max_client_to_self_delay: Some(6),
                    client_trusts_lsp: Some(true),
                    disable_client_reserve: Some(false),
                    existing_client_buys: Some(ExistingClientBuys::Open),
                    inbound_splice_min_depth: Some(7),
                    ..Lsps2Config::default_preset()
                },
                stack: WalletStack {
                    wallet: WalletBackendConfig {
                        fulcrum_enable: true,
                        rgs_enable: Some(true),
                        rgs_peers: strings(&["p1", "p2"]),
                    },
                    backup: Some(BackupConfig::Posix {
                        directory: "/mnt/b".into(),
                        encryption_passphrase_file: Some("/run/p".into()),
                    }),
                    proxy: Some(ProxyConfig {
                        bind_addresses: strings(&["0.0.0.0"]),
                        firewall_interfaces: strings(&["eth2"]),
                        http_redirect: Some(false),
                        tls: ProxyTls::Acme {
                            email: Some("a@example.test".into()),
                            accept_terms: true,
                            dns_provider: Some("dns".into()),
                            environment_file: Some("/run/env".into()),
                        },
                        vss: Some(VssVhostConfig {
                            vhost: vhost("v.test"),
                            max_request_body_size: Some(8),
                        }),
                        esplora: Some(vhost("e.test")),
                        rgs: Some(vhost("r.test")),
                    }),
                },
                peers: Vec::new(),
            }),
        }
    );
}

#[test]
fn manual_tls_certificates_and_s3() {
    let d = on(
        "wallet-backend",
        &[
            "--no-rgs",
            "--backup-s3-bucket",
            "b",
            "--backup-s3-endpoint",
            "e",
            "--backup-s3-region",
            "r",
            "--backup-s3-key-file",
            "/k",
            "--backup-s3-secret-key-file",
            "/s",
            "--backup-s3-path-prefix",
            "/x",
            "--backup-s3-uri-style",
            "path",
            "--backup-passphrase-file",
            "/p",
            "--proxy-manual-tls",
            "--proxy-http-redirect",
            "--proxy-vss-domain",
            "v.test",
            "--proxy-vss-cert",
            "/vc",
            "--proxy-vss-key",
            "/vk",
            "--proxy-esplora-domain",
            "e.test",
            "--proxy-esplora-cert",
            "/ec",
            "--proxy-esplora-key",
            "/ek",
            "--proxy-rgs-domain",
            "r.test",
            "--proxy-rgs-cert",
            "/rc",
            "--proxy-rgs-key",
            "/rk",
        ],
    )
    .expect("parses");
    let stack = stack(&d);
    assert_eq!(stack.wallet.rgs_enable, Some(false));
    assert_eq!(
        stack.backup,
        Some(BackupConfig::S3(S3Backup {
            passphrase_file: "/p".into(),
            bucket: "b".into(),
            endpoint: "e".into(),
            region: "r".into(),
            key_file: "/k".into(),
            secret_key_file: "/s".into(),
            uri_style: S3UriStyle::Path,
            path_prefix: "/x".into(),
        }))
    );
    let proxy = stack.proxy.as_ref().expect("a proxy");
    assert_eq!(proxy.tls, ProxyTls::Manual);
    assert_eq!(proxy.http_redirect, Some(true));
    let certificates: Vec<_> = proxy
        .vhosts()
        .map(|(_, v)| {
            (
                v.ssl_certificate.as_deref(),
                v.ssl_certificate_key.as_deref(),
            )
        })
        .collect();
    assert_eq!(
        certificates,
        [
            (Some("/vc"), Some("/vk")),
            (Some("/ec"), Some("/ek")),
            (Some("/rc"), Some("/rk"))
        ]
    );
}

#[test]
fn acknowledge_no_backup_flag_and_conflicts() {
    let d = generate(&[
        "--profile",
        "wallet-backend",
        "--network",
        "mainnet",
        "--acknowledge-no-backup",
    ])
    .expect("parses");
    assert_eq!(stack(&d).backup, Some(BackupConfig::AcknowledgedNone));
    assert_eq!(
        generate(&[
            "--profile",
            "wallet-backend",
            "--network",
            "mainnet",
            "--acknowledge-no-backup",
            "--backup-posix",
            "/mnt/b",
        ]),
        Err(E::ConflictingFlags {
            first: "--acknowledge-no-backup",
            second: "--backup-posix",
        })
    );
    assert_eq!(
        generate(&[
            "--profile",
            "wallet-backend",
            "--network",
            "mainnet",
            "--acknowledge-no-backup",
            "--backup-passphrase-file",
            "/run/p",
        ]),
        Err(E::ConflictingFlags {
            first: "--acknowledge-no-backup",
            second: "--backup-passphrase-file",
        })
    );
    assert_eq!(
        generate(&[
            "--profile",
            "wallet-backend",
            "--network",
            "mainnet",
            "--acknowledge-no-backup",
            "--backup-s3-bucket",
            "b",
        ]),
        Err(E::ConflictingFlags {
            first: "--acknowledge-no-backup",
            second: "--backup-s3-bucket",
        })
    );
}

#[test]
fn explicit_lsps2_terms_override_the_preset() {
    let d = on("full-lsp", &["--lsps2-opening-fee-ppm", "1"]).expect("parses");
    assert_eq!(
        full(d).lsps2,
        Lsps2Config {
            opening_fee_ppm: 1,
            ..Lsps2Config::default_preset()
        }
    );
}

#[test]
fn full_lsp_terms_without_the_preset() {
    let terms = [
        ["--lsps2-opening-fee-ppm", "1"],
        ["--lsps2-min-opening-fee-msat", "2"],
        ["--lsps2-min-payment-size-msat", "3"],
        ["--lsps2-max-payment-size-msat", "4"],
        ["--lsps2-over-provisioning-ppm", "5"],
    ];
    let run = |skip: Option<usize>| {
        let mut args = vec!["--profile", "full-lsp", "--network", "signet"];
        for (i, term) in terms.iter().enumerate() {
            if Some(i) != skip {
                args.extend(term);
            }
        }
        generate(&args)
    };
    let l = full(run(None).expect("parses")).lsps2;
    assert_eq!(
        (
            l.opening_fee_ppm,
            l.min_opening_fee_msat,
            l.min_payment_size_msat,
            l.max_payment_size_msat,
            l.over_provisioning_ppm
        ),
        (1, 2, 3, 4, 5)
    );
    for (i, term) in terms.iter().enumerate() {
        assert_eq!(
            run(Some(i)),
            Err(E::MissingLsps2Term {
                flag: FLAGS
                    .iter()
                    .find(|f| f.name == term[0])
                    .expect("a flag")
                    .name
            })
        );
    }
}

#[test]
fn required_flags() {
    assert_eq!(generate(&[]), Err(E::MissingFlag { flag: "--profile" }));
    assert_eq!(
        generate(&["--profile", "private-node"]),
        Err(E::MissingFlag { flag: "--network" })
    );
    assert_eq!(
        generate(&["--profile", "routing-node", "--network", "signet"]),
        Err(E::MissingFlag { flag: "--alias" })
    );
}

#[test]
fn flags_are_gated_by_profile() {
    use ProfileKind::*;
    for (profile, kind, flags) in [
        (
            "wallet-backend",
            WalletBackend,
            &[
                "--alias",
                "--announcement-address",
                "--node-bind",
                "--node-firewall-interface",
                "--node-log-level",
                "--lsps2-preset",
            ][..],
        ),
        (
            "private-node",
            PrivateNode,
            &[
                "--alias",
                "--announcement-address",
                "--lsps2-preset",
                "--rgs-peer",
                "--backup-posix",
                "--proxy-bind",
            ],
        ),
        (
            "routing-node",
            RoutingNode,
            &[
                "--lsps2-preset",
                "--rgs-peer",
                "--backup-posix",
                "--proxy-bind",
            ],
        ),
    ] {
        for flag in flags {
            assert_eq!(
                on(profile, &[flag, "x"]),
                Err(E::FlagNotAllowedForProfile {
                    flag: FLAGS.iter().find(|f| f.name == *flag).expect("a flag").name,
                    profile: kind,
                }),
                "{profile} {flag}"
            );
        }
    }
    assert!(on("private-node", &["--node-bind", "::1"]).is_ok());
}

#[test]
fn conflicting_flags() {
    for (args, first, second) in [
        (
            &["--proxy-manual-tls", "--proxy-acme-accept-terms"][..],
            "--proxy-manual-tls",
            "--proxy-acme-accept-terms",
        ),
        (
            &["--backup-s3-bucket", "b", "--backup-posix", "/b"],
            "--backup-posix",
            "--backup-s3-bucket",
        ),
        (&["--no-rgs", "--rgs"], "--rgs", "--no-rgs"),
        (
            &["--proxy-http-redirect", "--no-proxy-http-redirect"],
            "--proxy-http-redirect",
            "--no-proxy-http-redirect",
        ),
    ] {
        assert_eq!(
            on("wallet-backend", args),
            Err(E::ConflictingFlags { first, second })
        );
    }
}

#[test]
fn orphan_flags() {
    for (flag, requires) in [
        ("--proxy-vss-cert", "--proxy-vss-domain"),
        ("--proxy-vss-key", "--proxy-vss-domain"),
        ("--proxy-vss-max-body-size", "--proxy-vss-domain"),
        ("--proxy-esplora-cert", "--proxy-esplora-domain"),
        ("--proxy-esplora-key", "--proxy-esplora-domain"),
        ("--proxy-rgs-cert", "--proxy-rgs-domain"),
        ("--proxy-rgs-key", "--proxy-rgs-domain"),
    ] {
        assert_eq!(
            on("wallet-backend", &[flag, "1"]),
            Err(E::FlagRequires { flag, requires })
        );
    }
    assert_eq!(
        on("wallet-backend", &["--backup-passphrase-file", "/p"]),
        Err(E::FlagRequires {
            flag: "--backup-passphrase-file",
            requires: "--backup-posix or --backup-s3-bucket"
        })
    );
}

#[test]
fn a_partial_s3_set_names_what_is_missing() {
    let all = S3_REQUIRED.into_iter().chain(["--backup-passphrase-file"]);
    for missing in all.clone() {
        let mut args = Vec::new();
        for flag in all.clone().filter(|f| *f != missing) {
            args.extend([flag, "/v"]);
        }
        let given_first = if missing == "--backup-s3-bucket" {
            "--backup-s3-endpoint"
        } else {
            "--backup-s3-bucket"
        };
        assert_eq!(
            on("wallet-backend", &args),
            Err(E::FlagRequires {
                flag: given_first,
                requires: missing
            })
        );
    }
}

#[test]
fn duplicates() {
    for args in [
        &["--hostname", "a", "--hostname", "b"][..],
        &["--no-hardened", "--no-hardened"],
    ] {
        assert_eq!(
            on("private-node", args),
            Err(E::DuplicateFlag {
                flag: FLAGS
                    .iter()
                    .find(|f| f.name == args[0])
                    .expect("a flag")
                    .name
            })
        );
    }
}

#[test]
fn values() {
    assert_eq!(
        on("private-node", &["--hostname"]),
        Err(E::MissingValue { flag: "--hostname" })
    );
    assert_eq!(
        on("private-node", &["--hostname", "--no-hardened"]),
        Err(E::MissingValue { flag: "--hostname" })
    );
    assert_eq!(
        on("private-node", &["--no-hardened=false"]),
        Err(E::UnexpectedValue {
            flag: "--no-hardened"
        })
    );
    assert_eq!(
        on("private-node", &["--bitcoind-db-cache", "lots"]),
        Err(E::InvalidValue {
            flag: "--bitcoind-db-cache",
            value: "lots".into(),
            expected: "a number of MiB"
        })
    );
    assert_eq!(
        on("full-lsp", &["--lsps2-min-opening-fee-msat", "-1"])
            .map(|d| full(d).lsps2.min_opening_fee_msat),
        Ok(-1)
    );
    assert_eq!(
        on("private-node", &["--node-log-level", "debug"]),
        Err(E::InvalidValue {
            flag: "--node-log-level",
            value: "debug".into(),
            expected: "a log level"
        })
    );
}

#[test]
fn an_unknown_flag_is_named_without_its_value() {
    for argument in [
        "--s3-secret=hunter2",
        "--s3-secret/run/hunter2",
        "--s3-secret hunter2",
    ] {
        let error = run(&[argument]).expect_err("unknown");
        assert_eq!(
            error,
            E::UnknownFlag {
                name: "--s3-secret".into()
            }
        );
        assert_eq!(error.to_string(), "unknown flag --s3-secret");
    }
}

#[test]
fn a_stray_argument_is_reported_by_position_alone() {
    for args in [
        &["--non-interactive", "dir", "hunter2"][..],
        &["--non-interactive", "--fulcrum", "-khunter2"],
        &["dir", "--fulcrum", "hunter2"],
    ] {
        let error = run(args).expect_err("stray");
        assert_eq!(error, E::UnexpectedPositional { position: 3 });
        assert_eq!(error.to_string(), "unexpected argument at position 3");
    }
}

#[test]
fn non_utf8_is_reported_by_position() {
    use std::os::unix::ffi::OsStringExt;
    let args = [OsString::from("--help-me"), OsString::from_vec(vec![0xff])];
    assert_eq!(parse(args), Err(E::NonUtf8Argument { position: 2 }));
}

#[test]
fn skill() {
    assert_eq!(run(&["--skill"]), Ok(Command::Skill));
    assert_eq!(
        run(&["--skill=foo"]),
        Err(E::UnexpectedValue { flag: "--skill" })
    );
    assert!(SKILL.starts_with("---\nname: deploy-tender-stack\ndescription: "));
}

#[test]
fn json_mode() {
    let private = ["--profile", "private-node", "--network", "regtest"];
    let with = |first: &[&str]| run(&[first, &private[..]].concat());
    assert!(matches!(
        with(&["--non-interactive", "--json", "repo"]),
        Ok(Command::Report {
            target: Target::Repository { .. },
            ..
        })
    ));
    assert!(matches!(
        with(&["--non-interactive", "--json", "--toml-only"]),
        Ok(Command::Report {
            target: Target::File { .. },
            ..
        })
    ));
    let requires = Err(E::FlagRequires {
        flag: "--json",
        requires: "--non-interactive",
    });
    assert_eq!(run(&["repo", "--json"]), requires);
    assert_eq!(with(&["repo", "--json"]), requires);
    assert_eq!(
        with(&["--non-interactive", "--json", "--toml-only", "-"]),
        Err(E::ConflictingFlags {
            first: "--json",
            second: "--toml-only -"
        })
    );
}

#[test]
fn json_is_wanted_wherever_it_stands() {
    let wants = |args: &[&str]| wants_json(&args.iter().map(OsString::from).collect::<Vec<_>>());
    assert!(wants(&["--bogus", "--json"]));
    assert!(wants(&["--json=yes"]));
    assert!(!wants(&["--jsonx", "--alias=--json"]));
}

#[test]
fn peer_flags_repeat_and_keep_their_order() {
    let d = on(
        "private-node",
        &[
            "--peer",
            "a@h:1,100000",
            "--peer=b@h:2,200000,min=40000,announce=false",
        ],
    )
    .expect("two peers");
    assert_eq!(
        d.profile.peers(),
        [
            Peer {
                uri: "a@h:1".to_owned(),
                capacity_sats: 100_000,
                announce: None,
                min_channel_sats: None,
            },
            Peer {
                uri: "b@h:2".to_owned(),
                capacity_sats: 200_000,
                announce: Some(false),
                min_channel_sats: Some(40_000),
            },
        ]
    );
    for profile in ["routing-node", "full-lsp"] {
        let d = on(profile, &["--peer", "a@h:1,100000"]).expect("a peer");
        assert_eq!(d.profile.peers().len(), 1, "{profile}");
    }
    assert_eq!(
        on("wallet-backend", &["--peer", "a@h:1,100000"]),
        Err(E::FlagNotAllowedForProfile {
            flag: "--peer",
            profile: ProfileKind::WalletBackend,
        })
    );
}

#[test]
fn a_broken_peer_flag_names_its_problem() {
    for (value, problem) in [
        ("a@h:1", PeerSyntax::MissingCapacity),
        (
            "a@h:1,many",
            PeerSyntax::NotSats {
                key: "capacity_sats",
            },
        ),
        ("a@h:1,1000,min=", PeerSyntax::NotSats { key: "min" }),
        (
            "a@h:1,1000,announce=yes",
            PeerSyntax::NotBool { key: "announce" },
        ),
        (
            "a@h:1,1000,min",
            PeerSyntax::NotKeyValue {
                part: "min".to_owned(),
            },
        ),
        (
            "a@h:1,1000,fee=1",
            PeerSyntax::UnknownKey {
                key: "fee".to_owned(),
            },
        ),
        (
            "a@h:1,1000,min=1,min=2",
            PeerSyntax::DuplicateKey { key: "min" },
        ),
    ] {
        assert_eq!(
            on("private-node", &["--peer", value]),
            Err(E::InvalidPeer {
                value: value.to_owned(),
                problem,
            })
        );
    }
}

#[test]
fn any_metrics_flag_writes_the_table() {
    let metrics = |extra: &[&str]| {
        let mut args = vec![
            "--non-interactive",
            "--toml-only",
            "-",
            "--profile",
            "private-node",
            "--network",
            "regtest",
        ];
        args.extend_from_slice(extra);
        match parse(args.into_iter().map(OsString::from)) {
            Ok(Command::Write {
                source: Source::Flags(d),
                ..
            }) => Ok(d.metrics),
            Ok(other) => panic!("{other:?}"),
            Err(e) => Err(e),
        }
    };
    assert_eq!(metrics(&[]), Ok(None));
    assert_eq!(metrics(&["--metrics"]), Ok(Some(MetricsConfig::default())));
    assert_eq!(
        metrics(&["--metrics-label", "a=b=c"]),
        Ok(Some(MetricsConfig {
            external_labels: [("a".to_owned(), "b=c".to_owned())].into(),
            ..MetricsConfig::default()
        }))
    );
    assert_eq!(
        metrics(&["--metrics-label", "a"]),
        Err(CliError::InvalidValue {
            flag: "--metrics-label",
            value: "a".to_owned(),
            expected: "key=value",
        })
    );
    assert_eq!(
        metrics(&["--metrics-label", "a=1", "--metrics-label", "a=2"]),
        Err(CliError::DuplicateLabel {
            name: "a".to_owned()
        })
    );
}
