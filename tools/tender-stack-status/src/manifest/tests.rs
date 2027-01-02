//! Spec: specs/deployment-and-bootstrap.md: the manifest the module writes, read back, and each way one is unusable.

use super::*;

const FULL: &str = r#"{
  "tools": {"systemctl": "/bin/systemctl", "busctl": "/bin/busctl"},
  "daemons": [
    {"unit": "bitcoind-regtest.service", "kind": "bitcoind", "network": "regtest", "cli": "/b/cli"},
    {"unit": "esplora-regtest.service", "kind": "esplora", "network": "regtest", "url": "http://127.0.0.1:1"},
    {"unit": "fulcrum-regtest.service", "kind": "fulcrum", "network": "regtest"},
    {"unit": "vss-server-regtest.service", "kind": "vss-server", "network": "regtest", "pgbackrest": null},
    {"unit": "rgs-regtest.service", "kind": "rgs", "network": "regtest", "update_time": "/r/t", "max_age_secs": 14400, "snapshot_stats": "/r/s", "utxo_check_stats": "/r/u"},
    {"unit": "ldk-server-regtest.service", "kind": "ldk-server", "network": "regtest", "cli": "/l/cli", "funding_coins": true, "utxo_pool_status_file": "/var/lib/tender-stack-utxo-pool-regtest/last-run.json", "utxo_pool_interval_secs": 300},
    {"unit": "nginx.service"}
  ],
  "checks": [{"service": "a.service", "timer": "a.timer"}],
  "pairing": []
}"#;

fn daemon_of(unit: &str, kind: Kind) -> Daemon {
    Daemon {
        unit: unit.into(),
        service: Some(Service {
            network: "regtest".into(),
            kind,
        }),
    }
}

#[test]
fn every_kind_of_entry_is_read() {
    let expected = Manifest {
        tools: Tools {
            systemctl: "/bin/systemctl".into(),
            busctl: "/bin/busctl".into(),
        },
        daemons: vec![
            daemon_of(
                "bitcoind-regtest.service",
                Kind::Bitcoind {
                    cli: "/b/cli".into(),
                },
            ),
            daemon_of(
                "esplora-regtest.service",
                Kind::Esplora {
                    url: "http://127.0.0.1:1".into(),
                },
            ),
            daemon_of("fulcrum-regtest.service", Kind::Other("fulcrum".into())),
            daemon_of(
                "vss-server-regtest.service",
                Kind::VssServer { pgbackrest: None },
            ),
            daemon_of(
                "rgs-regtest.service",
                Kind::Rgs {
                    update_time: "/r/t".into(),
                    max_age_secs: Some(14400),
                    snapshot_stats: Some("/r/s".into()),
                    utxo_check_stats: Some("/r/u".into()),
                },
            ),
            daemon_of(
                "ldk-server-regtest.service",
                Kind::LdkServer {
                    cli: "/l/cli".into(),
                    funding_coins: true,
                    utxo_pool_status_file: Some(
                        "/var/lib/tender-stack-utxo-pool-regtest/last-run.json".into(),
                    ),
                    utxo_pool_interval_secs: Some(300),
                },
            ),
            Daemon {
                unit: "nginx.service".into(),
                service: None,
            },
        ],
        checks: vec![Check {
            service: "a.service".into(),
            timer: "a.timer".into(),
        }],
        pairing: vec![],
        wireguard: None,
    };
    assert_eq!(Manifest::parse(FULL), Ok(expected));
}

#[test]
fn wireguard_tunnels_require_ip_and_valid_ipv4_addresses() {
    let text = r#"{
      "tools": {"systemctl": "/bin/systemctl", "busctl": "/bin/busctl", "ip": "/bin/ip"},
      "daemons": [],
      "checks": [],
      "pairing": [],
      "wireguard_tunnels": [
        {
          "unit": "tender-stack-relay-wg.service",
          "interface": "wg-relay",
          "addresses": [
            {
              "label": "tunnel address",
              "address": "10.100.0.1",
              "options": "services.tender-stack.relay.tunnel.address"
            }
          ]
        }
      ]
    }"#;
    assert_eq!(
        Manifest::parse(text).unwrap().wireguard,
        Some(WireguardCheck {
            ip: "/bin/ip".into(),
            tunnels: vec![WireguardTunnel {
                unit: "tender-stack-relay-wg.service".into(),
                interface: "wg-relay".into(),
                addresses: vec![TunnelAddress {
                    label: "tunnel address".into(),
                    address: Ipv4Addr::new(10, 100, 0, 1),
                    options: "services.tender-stack.relay.tunnel.address".into(),
                }],
            }],
        })
    );

    let missing_ip = text.replace(r#", "ip": "/bin/ip""#, "");
    assert_eq!(
        Manifest::parse(&missing_ip),
        Err(ManifestErrorKind::Field(FieldError {
            field: "tools.ip".into()
        }))
    );

    let bad_ip = text.replace("10.100.0.1", "not-an-ip");
    assert_eq!(
        Manifest::parse(&bad_ip),
        Err(ManifestErrorKind::Field(FieldError {
            field: "wireguard_tunnels[0].addresses[0].address".into()
        }))
    );
}

#[test]
fn pairing_entries_are_parsed_and_validated() {
    let text = r#"{
      "tools": {"systemctl": "/bin/systemctl", "busctl": "/bin/busctl"},
      "daemons": [],
      "checks": [],
      "pairing": [
        {
          "network": "mutinynet",
          "esplora": "https://esplora.example.test",
          "vss": "https://vss.example.test/vss",
          "rgs": "https://rgs.example.test/snapshot/v2",
          "rgs_pruned": "https://rgs.example.test/snapshot/v2/pruned",
          "lsp_address": "203.0.113.10:39735",
          "lsps2_token_required": true
        },
        {
          "network": "regtest",
          "rgs": null
        }
      ]
    }"#;
    let parsed = Manifest::parse(text).expect("valid pairing");
    assert_eq!(
        parsed.pairing,
        vec![
            PairingEntry {
                network: "mutinynet".into(),
                esplora: Some("https://esplora.example.test".into()),
                vss: Some("https://vss.example.test/vss".into()),
                rgs: Some("https://rgs.example.test/snapshot/v2".into()),
                rgs_pruned: Some("https://rgs.example.test/snapshot/v2/pruned".into()),
                lsp_address: Some("203.0.113.10:39735".into()),
                lsps2_token_required: true,
            },
            PairingEntry {
                network: "regtest".into(),
                esplora: None,
                vss: None,
                rgs: None,
                rgs_pruned: None,
                lsp_address: None,
                lsps2_token_required: false,
            },
        ]
    );

    let bad = r#"{
      "tools": {"systemctl": "/bin/systemctl", "busctl": "/bin/busctl"},
      "daemons": [],
      "checks": [],
      "pairing": [{"network": "mutinynet", "esplora": 123}]
    }"#;
    assert_eq!(
        Manifest::parse(bad),
        Err(ManifestErrorKind::Field(FieldError {
            field: "pairing[0].esplora".into()
        }))
    );
}

#[test]
fn a_missing_or_mistyped_member_is_named() {
    let cases = [
        (r#"{}"#, "tools"),
        (r#"{"tools":{"systemctl":"s"}}"#, "tools.busctl"),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"checks":[]}"#,
            "daemons",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"esplora","network":"n"}],"checks":[]}"#,
            "daemons[0].url",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"vss-server","network":"n"}],"checks":[]}"#,
            "daemons[0].pgbackrest",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"rgs","network":"n","update_time":"/r/t","snapshot_stats":123}],"checks":[],"pairing":[]}"#,
            "daemons[0].snapshot_stats",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"rgs","network":"n","update_time":"/r/t","utxo_check_stats":123}],"checks":[],"pairing":[]}"#,
            "daemons[0].utxo_check_stats",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"ldk-server","network":"n","cli":"/l/cli","funding_coins":"yes"}],"checks":[],"pairing":[]}"#,
            "daemons[0].funding_coins",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"rgs","network":"n","update_time":"/r/t","max_age_secs":"4h"}],"checks":[],"pairing":[]}"#,
            "daemons[0].max_age_secs",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[{"unit":"u","kind":"ldk-server","network":"n","cli":"/l/cli","utxo_pool_interval_secs":"5m"}],"checks":[],"pairing":[]}"#,
            "daemons[0].utxo_pool_interval_secs",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[],"checks":[],"pairing":[{"network":"n","rgs_pruned":true}]}"#,
            "pairing[0].rgs_pruned",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[],"checks":[],"pairing":[{"network":"n","lsps2_token_required":"yes"}]}"#,
            "pairing[0].lsps2_token_required",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[],"checks":[{"service":"s","timer":1}],"pairing":[]}"#,
            "checks[0].timer",
        ),
        (
            r#"{"tools":{"systemctl":"s","busctl":"b"},"daemons":[],"checks":[]}"#,
            "pairing",
        ),
    ];
    for (text, field) in cases {
        assert_eq!(
            Manifest::parse(text),
            Err(ManifestErrorKind::Field(FieldError {
                field: field.into()
            })),
            "{text}"
        );
    }
}

#[test]
fn an_unreadable_or_unparsable_file_is_reported_with_its_path() {
    let missing = Path::new("/nonexistent/status.json");
    let error = Manifest::load(missing).unwrap_err();
    assert_eq!(error.path, missing);
    assert!(matches!(
        error.kind,
        ManifestErrorKind::Read {
            kind: io::ErrorKind::NotFound,
            ..
        }
    ));
    assert!(matches!(
        Manifest::parse("{"),
        Err(ManifestErrorKind::Json(_))
    ));
}
