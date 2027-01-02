//! Spec: specs/deployment-and-bootstrap.md: the metrics written for a report, and what they leave out.

use super::*;
use crate::manifest::{Kind, Service};
use crate::verdict::{CheckStatus, CheckVerdict, Networks, ProbeError, Reason, UnitStatus};

fn details(text: &str) -> Details {
    match JsonValue::parse(text).expect(text) {
        JsonValue::Object(members) => members.into_iter().collect(),
        other => panic!("not an object: {other:?}"),
    }
}

fn unit(name: &str, service: Option<(&str, Kind)>, reason: Option<Reason>) -> UnitStatus {
    UnitStatus {
        unit: name.into(),
        service: service.map(|(network, kind)| Service {
            network: network.into(),
            kind,
        }),
        reason,
        shown: Err(ProbeError::TimedOut {
            tool: "secret-error-text".into(),
        }),
    }
}

fn check(name: &str, verdict: CheckVerdict) -> CheckStatus {
    CheckStatus {
        unit: format!("{name}.service"),
        timer: format!("{name}.timer"),
        verdict,
        last_trigger_monotonic: Some(7),
        shown: Ok(Default::default()),
    }
}

fn service(kind: &str, networks: &[(&str, &str)]) -> Networks {
    Networks {
        kind: kind.into(),
        networks: networks
            .iter()
            .map(|(network, facts)| ((*network).to_owned(), details(facts)))
            .collect(),
    }
}

fn samples(metrics: &str) -> Vec<&str> {
    metrics.lines().filter(|l| !l.starts_with('#')).collect()
}

fn full() -> Report {
    let bitcoind = Kind::Bitcoind {
        cli: "/secret/path".into(),
    };
    Report {
        units: vec![
            unit("bitcoind-a.service", Some(("a", bitcoind)), None),
            unit("nginx.service", None, Some(Reason::NotActive)),
        ],
        checks: vec![
            check("one", CheckVerdict::Ok),
            check("two", CheckVerdict::Unhealthy(Reason::Failed)),
            check("three", CheckVerdict::Skipped),
        ],
        services: vec![
            service(
                "bitcoind",
                &[(
                    "a",
                    r#"{"chain": "main", "blocks": 1, "headers": 2, "initial_block_download": true}"#,
                )],
            ),
            service("esplora", &[("a", r#"{"tip_height": 3}"#)]),
            service(
                "rgs",
                &[(
                    "a",
                    r#"{"update_time": 4, "age_seconds": -5, "freshness_result": "success",
                        "snapshot_stats": {"dual_endpoints": true, "kept_channels": 20, "candidate_channels": 21,
                            "kept_nodes": 22, "candidate_nodes": 23,
                            "pinned_nodes_count": 24, "pinned_channels": 25,
                            "entered_channels_7d": 26, "evicted_channels_7d": 27,
                            "entered_nodes_7d": 28, "evicted_nodes_7d": 29},
                        "utxo_check_stats": {"utxo_check_degraded": true,
                            "utxo_mass_spend_breaker_tripped": false,
                            "utxo_breaker_observed_absent": 11,
                            "utxo_excluded_channels": 3,
                            "utxo_absent_grace_channels": 2,
                            "utxo_unchecked_channels": 4,
                            "utxo_needs_backfill_channels": 5,
                            "utxo_requests": 6,
                            "utxo_backfill_blocks": 7,
                            "utxo_txid_refresh_blocks": 1,
                            "utxo_check_duration_ms": 1234,
                            "utxo_last_tip_height": 888}}"#,
                )],
            ),
            service(
                "vss-server",
                &[(
                    "a",
                    r#"{"backup": {"status_code": 0, "status": "ok",
                        "last": {"label": "secret-label", "type": "full", "stopped": 6}}}"#,
                )],
            ),
            service(
                "ldk-server",
                &[(
                    "a",
                    r#"{"node": {"node_id": "secret-node-id", "best_block_height": 7},
                        "channels": {"count": 8},
                        "balances": {"total_onchain_balance_sats": 9,
                            "spendable_onchain_balance_sats": 10,
                            "total_anchor_channels_reserve_sats": 11,
                            "total_lightning_balance_sats": 12},
                        "funding_coins": {"confirmed_unlocked_count": 13,
                            "confirmed_unlocked_sats": 14,
                            "confirmed_unlocked_largest_sats": 15,
                            "unconfirmed_change_sats": 16,
                            "active_lsps2_buy_reservations_count": 17,
                            "pending_self_split_txid": "secret-txid",
                            "pending_self_split_age_blocks": 18,
                            "oldest_signed_unnegotiated_splice_age_secs": 19},
                        "utxo_pool": {"blocked": true, "txid": "secret-split-txid"}}"#,
                )],
            ),
        ],
        wireguard_routes: None,
    }
}

#[test]
fn every_metric_is_written_and_nothing_else_from_the_report() {
    let metrics = render(&full(), 100);
    assert_eq!(
        samples(&metrics),
        [
            "tender_stack_healthy 0",
            "tender_stack_status_scrape_timestamp_seconds 100",
            r#"tender_stack_unit_healthy{unit="bitcoind-a.service",kind="bitcoind",network="a"} 1"#,
            r#"tender_stack_unit_healthy{unit="nginx.service",kind="helper",network=""} 0"#,
            r#"tender_stack_check_healthy{unit="one.service",timer="one.timer"} 1"#,
            r#"tender_stack_check_healthy{unit="two.service",timer="two.timer"} 0"#,
            r#"tender_stack_check_healthy{unit="three.service",timer="three.timer"} 1"#,
            r#"tender_stack_bitcoind_blocks{network="a"} 1"#,
            r#"tender_stack_bitcoind_headers{network="a"} 2"#,
            r#"tender_stack_bitcoind_ibd{network="a"} 1"#,
            r#"tender_stack_esplora_tip_height{network="a"} 3"#,
            r#"tender_stack_rgs_update_timestamp_seconds{network="a"} 4"#,
            r#"tender_stack_rgs_age_seconds{network="a"} -5"#,
            r#"tender_stack_rgs_dual_endpoints{network="a"} 1"#,
            r#"tender_stack_rgs_channels_kept{network="a"} 20"#,
            r#"tender_stack_rgs_channels_candidate{network="a"} 21"#,
            r#"tender_stack_rgs_nodes_kept{network="a"} 22"#,
            r#"tender_stack_rgs_nodes_candidate{network="a"} 23"#,
            r#"tender_stack_rgs_pinned_nodes{network="a"} 24"#,
            r#"tender_stack_rgs_pinned_channels{network="a"} 25"#,
            r#"tender_stack_rgs_channels_entered_7d{network="a"} 26"#,
            r#"tender_stack_rgs_channels_evicted_7d{network="a"} 27"#,
            r#"tender_stack_rgs_nodes_entered_7d{network="a"} 28"#,
            r#"tender_stack_rgs_nodes_evicted_7d{network="a"} 29"#,
            r#"tender_stack_rgs_utxo_check_degraded{network="a"} 1"#,
            r#"tender_stack_rgs_utxo_mass_spend_breaker_tripped{network="a"} 0"#,
            r#"tender_stack_rgs_utxo_breaker_observed_absent{network="a"} 11"#,
            r#"tender_stack_rgs_utxo_excluded_channels{network="a"} 3"#,
            r#"tender_stack_rgs_utxo_absent_grace_channels{network="a"} 2"#,
            r#"tender_stack_rgs_utxo_unchecked_channels{network="a"} 4"#,
            r#"tender_stack_rgs_utxo_needs_backfill_channels{network="a"} 5"#,
            r#"tender_stack_rgs_utxo_requests{network="a"} 6"#,
            r#"tender_stack_rgs_utxo_backfill_blocks{network="a"} 7"#,
            r#"tender_stack_rgs_utxo_txid_refresh_blocks{network="a"} 1"#,
            r#"tender_stack_rgs_utxo_check_duration_seconds{network="a"} 1.234"#,
            r#"tender_stack_rgs_utxo_last_tip_height{network="a"} 888"#,
            r#"tender_stack_vss_backup_status_code{network="a"} 0"#,
            r#"tender_stack_vss_last_backup_timestamp_seconds{network="a"} 6"#,
            r#"tender_stack_ldk_best_block_height{network="a"} 7"#,
            r#"tender_stack_ldk_channels{network="a"} 8"#,
            r#"tender_stack_ldk_onchain_balance_sats{network="a"} 9"#,
            r#"tender_stack_ldk_spendable_onchain_balance_sats{network="a"} 10"#,
            r#"tender_stack_ldk_anchor_reserve_sats{network="a"} 11"#,
            r#"tender_stack_ldk_lightning_balance_sats{network="a"} 12"#,
            r#"tender_stack_lsps2_confirmed_utxo_count{network="a"} 13"#,
            r#"tender_stack_lsps2_confirmed_utxo_total_sats{network="a"} 14"#,
            r#"tender_stack_lsps2_confirmed_utxo_largest_sats{network="a"} 15"#,
            r#"tender_stack_lsps2_unconfirmed_change_sats{network="a"} 16"#,
            r#"tender_stack_lsps2_active_buy_reservations{network="a"} 17"#,
            r#"tender_stack_lsps2_pending_split_age_blocks{network="a"} 18"#,
            r#"tender_stack_lsps2_signed_splice_age_secs{network="a"} 19"#,
            r#"tender_stack_lsps2_utxo_pool_blocked{network="a"} 1"#,
        ]
    );
    assert!(!metrics.contains("secret"), "{metrics}");
    assert!(!metrics.ends_with('\n'), "{metrics}");
}

#[test]
fn a_fact_not_read_has_no_series() {
    let report = Report {
        units: Vec::new(),
        checks: Vec::new(),
        services: vec![
            service("bitcoind", &[("a", r#"{"error": "secret-error-text"}"#)]),
            service("esplora", &[("a", "{}")]),
            service(
                "rgs",
                &[
                    ("a", r#"{"freshness_result": null}"#),
                    ("b", r#"{"snapshot_stats": {"error": "secret-error-text"}}"#),
                    (
                        "c",
                        r#"{"utxo_check_stats": {"utxo_check_duration_ms": 2000, "utxo_last_tip_height": null}}"#,
                    ),
                    (
                        "d",
                        r#"{"utxo_check_stats": {"error": "secret-error-text", "utxo_check_duration_ms": -1}}"#,
                    ),
                ],
            ),
            service(
                "vss-server",
                &[
                    ("a", r#"{"backup": null}"#),
                    ("b", r#"{"backup": {"error": "secret-error-text"}}"#),
                    ("c", r#"{"backup": {"status_code": 2, "last": null}}"#),
                ],
            ),
            service(
                "ldk-server",
                &[(
                    "a",
                    r#"{"node": {"error": "secret-error-text"}, "channels": {"count": 0},
                        "balances": {"error": "secret-error-text"},
                        "funding_coins": {"pending_self_split_age_blocks": null,
                            "oldest_signed_unnegotiated_splice_age_secs": null},
                        "utxo_pool": {"blocked": null, "stale": true}}"#,
                )],
            ),
        ],
        wireguard_routes: None,
    };
    assert_eq!(
        samples(&render(&report, 1)),
        [
            "tender_stack_healthy 1",
            "tender_stack_status_scrape_timestamp_seconds 1",
            r#"tender_stack_rgs_utxo_check_duration_seconds{network="c"} 2"#,
            r#"tender_stack_vss_backup_status_code{network="c"} 2"#,
            r#"tender_stack_ldk_channels{network="a"} 0"#,
        ]
    );
}

#[test]
fn a_family_is_declared_once_ahead_of_all_its_networks() {
    let report = Report {
        units: Vec::new(),
        checks: Vec::new(),
        services: vec![service(
            "esplora",
            &[("a", r#"{"tip_height": 1}"#), ("b", r#"{"tip_height": 2}"#)],
        )],
        wireguard_routes: None,
    };
    let metrics = render(&report, 1);
    let (_, esplora) = metrics
        .split_once("tender_stack_status_scrape_timestamp_seconds 1\n")
        .expect("the timestamp");
    assert_eq!(
        esplora,
        "# HELP tender_stack_esplora_tip_height Esplora's tip height.\n\
         # TYPE tender_stack_esplora_tip_height gauge\n\
         tender_stack_esplora_tip_height{network=\"a\"} 1\n\
         tender_stack_esplora_tip_height{network=\"b\"} 2"
    );
}

#[test]
fn label_values_are_escaped() {
    let report = Report {
        units: vec![unit("a\\b\"c\nd", None, None)],
        checks: Vec::new(),
        services: Vec::new(),
        wireguard_routes: None,
    };
    assert_eq!(
        samples(&render(&report, 1))[2],
        r#"tender_stack_unit_healthy{unit="a\\b\"c\nd",kind="helper",network=""} 1"#
    );
}
