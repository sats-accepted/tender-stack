//! Spec: specs/deployment-and-bootstrap.md: the verdicts on what systemctl and busctl answer, the failures a VM does not produce included.

use super::*;

fn props(pairs: &[(&str, &str)]) -> Props {
    pairs
        .iter()
        .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
        .collect()
}

fn timed_out() -> ProbeError {
    ProbeError::TimedOut {
        tool: "systemctl".into(),
    }
}

fn timer() -> Shown {
    Ok(props(&[("LoadState", "loaded"), ("ActiveState", "active")]))
}

fn service(changes: &[(&str, &str)]) -> Shown {
    let mut service = props(&[
        ("LoadState", "loaded"),
        ("ActiveState", "inactive"),
        ("Job", ""),
        ("Result", "success"),
        ("InactiveEnterTimestampMonotonic", "100"),
    ]);
    service.extend(props(changes));
    Ok(service)
}

fn json(text: &str) -> JsonValue {
    JsonValue::parse(text).unwrap()
}

#[test]
fn daemon_verdicts() {
    let cases = [
        (
            Ok(props(&[("LoadState", "loaded"), ("ActiveState", "active")])),
            None,
        ),
        (
            Ok(props(&[
                ("LoadState", "not-found"),
                ("ActiveState", "inactive"),
            ])),
            Some(Reason::NotLoaded),
        ),
        (
            Ok(props(&[
                ("LoadState", "loaded"),
                ("ActiveState", "activating"),
            ])),
            Some(Reason::NotActive),
        ),
        (Ok(props(&[])), Some(Reason::NotLoaded)),
        (Err(timed_out()), Some(Reason::SystemctlError)),
    ];
    for (shown, reason) in cases {
        assert_eq!(daemon_reason(&shown), reason, "{shown:?}");
    }
}

#[test]
fn check_verdicts() {
    use CheckVerdict::{Ok as CheckOk, Skipped, Unhealthy};
    use Reason::*;
    let denied = || Err(ProbeError::MissingField);
    let not_found = Ok(props(&[
        ("LoadState", "not-found"),
        ("ActiveState", "inactive"),
    ]));
    let stopped = Ok(props(&[
        ("LoadState", "loaded"),
        ("ActiveState", "inactive"),
    ]));
    let cases = [
        (timer(), Ok(0), service(&[]), CheckOk),
        (timer(), Ok(100), service(&[]), CheckOk),
        (
            timer(),
            Ok(101),
            service(&[]),
            Unhealthy(DependencyFailedTrigger),
        ),
        (
            timer(),
            Ok(101),
            service(&[("Job", "0")]),
            Unhealthy(DependencyFailedTrigger),
        ),
        (timer(), Ok(101), service(&[("Job", "7")]), CheckOk),
        (
            timer(),
            Ok(101),
            service(&[("ActiveState", "activating")]),
            CheckOk,
        ),
        (
            timer(),
            Ok(1),
            service(&[("InactiveEnterTimestampMonotonic", "0")]),
            Unhealthy(DependencyFailedTrigger),
        ),
        (
            timer(),
            Ok(1),
            service(&[("InactiveEnterTimestampMonotonic", "")]),
            Unhealthy(SystemctlError),
        ),
        (
            timer(),
            Ok(0),
            service(&[("ActiveState", "failed"), ("Result", "exit-code")]),
            Unhealthy(Failed),
        ),
        (
            timer(),
            Ok(0),
            service(&[("Result", "exit-code")]),
            Unhealthy(BadResult),
        ),
        (timer(), Ok(0), service(&[("Result", "")]), CheckOk),
        (
            timer(),
            Ok(0),
            service(&[("LoadState", "not-found")]),
            Unhealthy(NotLoaded),
        ),
        (
            timer(),
            Ok(0),
            service(&[
                ("ConditionResult", "no"),
                ("ConditionTimestampMonotonic", "0"),
            ]),
            CheckOk,
        ),
        (
            timer(),
            Ok(0),
            service(&[
                ("ActiveState", "failed"),
                ("Result", "exit-code"),
                ("ConditionResult", "no"),
                ("ConditionTimestampMonotonic", "0"),
            ]),
            Unhealthy(Failed),
        ),
        (
            timer(),
            Ok(150),
            service(&[
                ("InactiveEnterTimestampMonotonic", "0"),
                ("ConditionResult", "no"),
                ("ConditionTimestampMonotonic", "150"),
            ]),
            Skipped,
        ),
        (
            timer(),
            Ok(200),
            service(&[
                ("ActiveState", "failed"),
                ("Result", "exit-code"),
                ("ConditionResult", "no"),
                ("ConditionTimestampMonotonic", "205"),
            ]),
            Skipped,
        ),
        (
            timer(),
            Ok(200),
            service(&[
                ("InactiveEnterTimestampMonotonic", "100"),
                ("ConditionResult", "no"),
                ("ConditionTimestampMonotonic", "150"),
            ]),
            Unhealthy(DependencyFailedTrigger),
        ),
        (not_found, Ok(0), service(&[]), Unhealthy(TimerNotLoaded)),
        (stopped, Ok(0), service(&[]), Unhealthy(TimerNotActive)),
        (timer(), denied(), service(&[]), Unhealthy(BusctlError)),
        (
            Err(timed_out()),
            Ok(0),
            service(&[]),
            Unhealthy(SystemctlError),
        ),
        (timer(), Ok(0), Err(timed_out()), Unhealthy(SystemctlError)),
    ];
    for (timer, trigger, shown, verdict) in cases {
        assert_eq!(
            check_verdict(&timer, &trigger, &shown),
            verdict,
            "{timer:?} {trigger:?} {shown:?}"
        );
    }
}

#[test]
fn trigger_replies() {
    assert_eq!(
        parse_trigger(r#"{"type":"t","data":18446744073709551615}"#),
        Ok(u64::MAX)
    );
    for reply in [
        "",
        "[]",
        r#"{"type":"s","data":"1"}"#,
        r#"{"type":"t","data":"1min"}"#,
        r#"{"type":"t","data":true}"#,
        r#"{"type":"t","data":1.0}"#,
        r#"{"type":"t","data":-1}"#,
        r#"{"type":"t"}"#,
    ] {
        assert_eq!(
            parse_trigger(reply),
            Err(ProbeError::BusctlReply {
                reply: reply.into()
            }),
            "{reply}"
        );
    }
}

#[test]
fn unit_paths_are_escaped_as_systemd_does() {
    let prefix = "/org/freedesktop/systemd1/unit/";
    for (unit, label) in [
        ("vss-a_b.timer", "vss_2da_5fb_2etimer"),
        ("9a1.timer", "_39a1_2etimer"),
        ("é@.timer", "_c3_a9_40_2etimer"),
    ] {
        assert_eq!(unit_path(unit), format!("{prefix}{label}"));
    }
}

#[test]
fn show_output_is_split_at_the_first_equals_sign() {
    assert_eq!(
        parse_show("A=b=c\nnoise\nJob=\n"),
        props(&[("A", "b=c"), ("Job", "")])
    );
}

#[test]
fn a_missing_field_is_an_error() {
    let empty = json("{}");
    for result in [
        ldk_node(&empty),
        ldk_channels(&empty),
        ldk_balances(&empty),
        ldk_funding_coins(&empty),
        last_backup(&json("[]")),
        last_backup(&json(r#"[{"backup":[]}]"#)),
    ] {
        assert_eq!(result, Err(ProbeError::MissingField));
    }
    assert_eq!(rgs_snapshot_stats(&empty), Err("reference_timestamp"));
    assert_eq!(rgs_utxo_check_stats(&empty), Err("reference_timestamp"));
    assert_eq!(bitcoind_chain(&empty), Err(ProbeError::MissingField));
}

#[test]
fn facts_are_projected_from_each_reply() {
    assert_eq!(
        bitcoind_chain(&json(
            r#"{"chain":"regtest","blocks":2,"headers":3,"initialblockdownload":false,"x":1}"#
        ))
        .map(JsonValue::Object),
        Ok(json(
            r#"{"chain":"regtest","blocks":2,"headers":3,"initial_block_download":false}"#
        ))
    );
    assert_eq!(
        ldk_node(&json(
            r#"{"node_id":"02","current_best_block":{"height":7}}"#
        )),
        Ok(json(r#"{"node_id":"02","best_block_height":7}"#))
    );
    assert_eq!(
        ldk_channels(&json(r#"{"channels":[{},{}]}"#)),
        Ok(json(r#"{"count":2}"#))
    );
    let balances = r#"{"total_onchain_balance_sats":1,"spendable_onchain_balance_sats":2,"total_anchor_channels_reserve_sats":3,"total_lightning_balance_sats":4}"#;
    assert_eq!(ldk_balances(&json(balances)), Ok(json(balances)));
    let funding = r#"{"confirmed_unlocked_sats":1000000,"confirmed_unlocked_count":4,"confirmed_unlocked_largest_sats":500000,"unconfirmed_change_sats":250000,"total_anchor_channels_reserve_sats":50000,"active_lsps2_buy_reservations_count":2,"active_lsps2_buy_reservations_sats":300000,"onchain_payment_fee_rate_sat_per_kwu":2500,"rolling_24h_split_fees_sats":1200,"pending_self_split_age_blocks":3,"oldest_signed_unnegotiated_splice_age_secs":42}"#;
    assert_eq!(
        ldk_funding_coins(&json(funding)),
        Ok(json(
            r#"{"confirmed_unlocked_sats":1000000,"confirmed_unlocked_count":4,"confirmed_unlocked_largest_sats":500000,"unconfirmed_change_sats":250000,"total_anchor_channels_reserve_sats":50000,"active_lsps2_buy_reservations_count":2,"active_lsps2_buy_reservations_sats":300000,"onchain_payment_fee_rate_sat_per_kwu":2500,"rolling_24h_split_fees_sats":1200,"pending_self_split_txid":null,"pending_self_split_age_blocks":3,"pending_self_split_age_secs":null,"oldest_signed_unnegotiated_splice_age_secs":42}"#
        ))
    );
}

#[test]
fn the_latest_backup_is_reported() {
    let info = json(
        r#"[{"status":{"code":0,"message":"ok"},"backup":[
            {"label":"old","type":"full","timestamp":{"stop":1}},
            {"label":"new","type":"incr","timestamp":{"start":2,"stop":3}}]}]"#,
    );
    assert_eq!(
        last_backup(&info),
        Ok(json(
            r#"{"status_code":0,"status":"ok","last":{"label":"new","type":"incr","stopped":3}}"#
        ))
    );
    let none = json(r#"[{"status":{"code":2,"message":"no valid backups"},"backup":[]}]"#);
    assert_eq!(
        last_backup(&none),
        Ok(json(
            r#"{"status_code":2,"status":"no valid backups","last":null}"#
        ))
    );
}

#[test]
fn utxo_pool_status_projects_blocked_and_omits_when_stale() {
    let blocked_doc = json(
        r#"{"version":1,"timestamp_unix_secs":1000,"outcome":"skipped","dry_run":false,
            "skipped":true,"skip_reason":"FeeRateExceedsCap","txid":null,
            "confirmed_utxos_before":1}"#,
    );
    let fresh = ldk_utxo_pool_status(&blocked_doc, 1900, Some(300)).unwrap();
    assert_eq!(fresh.get("stale"), Some(&JsonValue::Bool(false)));
    assert_eq!(fresh.get("blocked"), Some(&JsonValue::Bool(true)));

    let stale = ldk_utxo_pool_status(&blocked_doc, 1901, Some(300)).unwrap();
    assert_eq!(stale.get("stale"), Some(&JsonValue::Bool(true)));
    assert_eq!(stale.get("blocked"), Some(&JsonValue::Null));

    let wide = ldk_utxo_pool_status(&blocked_doc, 1901, Some(600)).unwrap();
    assert_eq!(wide.get("stale"), Some(&JsonValue::Bool(false)));
    assert_eq!(wide.get("blocked"), Some(&JsonValue::Bool(true)));

    let pending = json(
        r#"{"version":1,"timestamp_unix_secs":1000,"outcome":"skipped","dry_run":false,
            "skipped":true,"skip_reason":"PendingSplitInFlight","txid":null}"#,
    );
    let ok = ldk_utxo_pool_status(&pending, 1100, Some(300)).unwrap();
    assert_eq!(ok.get("blocked"), Some(&JsonValue::Bool(false)));
}

#[test]
fn rgs_snapshot_stats_projects_fields_and_rejects_bad_types() {
    let valid = json(
        r#"{
          "reference_timestamp": 1767225600,
          "max_published_reference": 1767225600,
          "update_time": 1767225612,
          "publish_nonce": 849201749201748192,
          "pruning_enabled": true,
          "drain_active": false,
          "candidate_channels": 38412,
          "kept_channels": 26000,
          "max_channels": 26000,
          "candidate_nodes": 9120,
          "kept_nodes": 6500,
          "max_nodes": null,
          "pinned_nodes_count": 1,
          "pinned_channels": 14,
          "entered_channels": 42,
          "evicted_channels": 40,
          "entered_nodes": 5,
          "evicted_nodes": 4,
          "entered_channels_7d": 318,
          "evicted_channels_7d": 310,
          "entered_nodes_7d": 37,
          "evicted_nodes_7d": 35
        }"#,
    );
    let projected = rgs_snapshot_stats(&valid).unwrap();
    assert_eq!(projected.get("publish_nonce"), None);
    assert_eq!(projected.get("dual_endpoints"), None);
    assert_eq!(projected.get("legacy_v2_drain_at"), None);
    assert_eq!(projected.get("kept_channels"), Some(&JsonValue::Int(26000)));
    assert_eq!(projected.get("max_channels"), Some(&JsonValue::Int(26000)));
    assert_eq!(projected.get("max_nodes"), Some(&JsonValue::Null));
    assert_eq!(projected.get("pinned_channels"), Some(&JsonValue::Int(14)));
    assert_eq!(projected.get("evicted_nodes_7d"), Some(&JsonValue::Int(35)));

    let dual = json(
        r#"{
          "reference_timestamp": 1767225600,
          "max_published_reference": 1767225600,
          "update_time": 1767225612,
          "pruning_enabled": true,
          "drain_active": true,
          "dual_endpoints": true,
          "legacy_v2_drain_at": 1767225600,
          "candidate_channels": 38412,
          "kept_channels": 26000,
          "max_channels": 26000,
          "candidate_nodes": 9120,
          "kept_nodes": 6500,
          "max_nodes": 6500,
          "pinned_nodes_count": 1,
          "pinned_channels": 14,
          "entered_channels": 42,
          "evicted_channels": 40,
          "entered_nodes": 5,
          "evicted_nodes": 4,
          "entered_channels_7d": 318,
          "evicted_channels_7d": 310,
          "entered_nodes_7d": 37,
          "evicted_nodes_7d": 35
        }"#,
    );
    let dual_projected = rgs_snapshot_stats(&dual).unwrap();
    assert_eq!(
        dual_projected.get("dual_endpoints"),
        Some(&JsonValue::Bool(true))
    );
    assert_eq!(
        dual_projected.get("legacy_v2_drain_at"),
        Some(&JsonValue::Int(1767225600))
    );

    let dual_null_drain = json(
        r#"{
          "reference_timestamp": 1767225600,
          "max_published_reference": 1767225600,
          "update_time": 1767225612,
          "pruning_enabled": true,
          "drain_active": false,
          "dual_endpoints": true,
          "legacy_v2_drain_at": null,
          "candidate_channels": 38412,
          "kept_channels": 26000,
          "max_channels": 26000,
          "candidate_nodes": 9120,
          "kept_nodes": 6500,
          "max_nodes": 6500,
          "pinned_nodes_count": 1,
          "pinned_channels": 14,
          "entered_channels": 42,
          "evicted_channels": 40,
          "entered_nodes": 5,
          "evicted_nodes": 4,
          "entered_channels_7d": 318,
          "evicted_channels_7d": 310,
          "entered_nodes_7d": 37,
          "evicted_nodes_7d": 35
        }"#,
    );
    assert_eq!(
        rgs_snapshot_stats(&dual_null_drain)
            .unwrap()
            .get("legacy_v2_drain_at"),
        Some(&JsonValue::Null)
    );

    let bad_dual = json(
        r#"{
          "reference_timestamp": 1,
          "max_published_reference": 1,
          "update_time": 1,
          "pruning_enabled": true,
          "drain_active": false,
          "dual_endpoints": "true",
          "candidate_channels": 1,
          "kept_channels": 1,
          "max_channels": null,
          "candidate_nodes": 2,
          "kept_nodes": 2,
          "max_nodes": null,
          "pinned_nodes_count": 0,
          "pinned_channels": 0,
          "entered_channels": 0,
          "evicted_channels": 0,
          "entered_nodes": 0,
          "evicted_nodes": 0,
          "entered_channels_7d": 0,
          "evicted_channels_7d": 0,
          "entered_nodes_7d": 0,
          "evicted_nodes_7d": 0
        }"#,
    );
    assert_eq!(rgs_snapshot_stats(&bad_dual), Err("dual_endpoints"));

    let bad_legacy_drain = json(
        r#"{
          "reference_timestamp": 1,
          "max_published_reference": 1,
          "update_time": 1,
          "pruning_enabled": true,
          "drain_active": true,
          "dual_endpoints": true,
          "legacy_v2_drain_at": "soon",
          "candidate_channels": 1,
          "kept_channels": 1,
          "max_channels": null,
          "candidate_nodes": 2,
          "kept_nodes": 2,
          "max_nodes": null,
          "pinned_nodes_count": 0,
          "pinned_channels": 0,
          "entered_channels": 0,
          "evicted_channels": 0,
          "entered_nodes": 0,
          "evicted_nodes": 0,
          "entered_channels_7d": 0,
          "evicted_channels_7d": 0,
          "entered_nodes_7d": 0,
          "evicted_nodes_7d": 0
        }"#,
    );
    assert_eq!(
        rgs_snapshot_stats(&bad_legacy_drain),
        Err("legacy_v2_drain_at")
    );

    let bad_cap = json(
        r#"{
          "reference_timestamp": 1,
          "max_published_reference": 1,
          "update_time": 1,
          "pruning_enabled": true,
          "drain_active": false,
          "candidate_channels": 1,
          "kept_channels": 1,
          "max_channels": "26000",
          "candidate_nodes": 2,
          "kept_nodes": 2,
          "max_nodes": null,
          "pinned_nodes_count": 0,
          "pinned_channels": 0,
          "entered_channels": 0,
          "evicted_channels": 0,
          "entered_nodes": 0,
          "evicted_nodes": 0,
          "entered_channels_7d": 0,
          "evicted_channels_7d": 0,
          "entered_nodes_7d": 0,
          "evicted_nodes_7d": 0
        }"#,
    );
    assert_eq!(rgs_snapshot_stats(&bad_cap), Err("max_channels"));

    let missing_cap = json(
        r#"{
          "reference_timestamp": 1,
          "max_published_reference": 1,
          "update_time": 1,
          "pruning_enabled": true,
          "drain_active": false,
          "candidate_channels": 1,
          "kept_channels": 1,
          "candidate_nodes": 2,
          "kept_nodes": 2,
          "max_nodes": null,
          "pinned_nodes_count": 0,
          "pinned_channels": 0,
          "entered_channels": 0,
          "evicted_channels": 0,
          "entered_nodes": 0,
          "evicted_nodes": 0,
          "entered_channels_7d": 0,
          "evicted_channels_7d": 0,
          "entered_nodes_7d": 0,
          "evicted_nodes_7d": 0
        }"#,
    );
    assert_eq!(rgs_snapshot_stats(&missing_cap), Err("max_channels"));
}

#[test]
fn rgs_utxo_check_stats_projects_fields_and_rejects_bad_types() {
    let valid = json(
        r#"{
          "reference_timestamp": 1767225600,
          "utxo_check_enabled": true,
          "utxo_check_degraded": false,
          "utxo_mass_spend_breaker_tripped": true,
          "utxo_breaker_observed_absent": 12,
          "utxo_excluded_channels": 3,
          "utxo_absent_grace_channels": 2,
          "utxo_unchecked_channels": 1,
          "utxo_needs_backfill_channels": 4,
          "utxo_requests": 9,
          "utxo_backfill_blocks": 2,
          "utxo_txid_refresh_blocks": 1,
          "utxo_check_duration_ms": 500,
          "utxo_last_tip_height": null,
          "ignored_future_field": true
        }"#,
    );
    let projected = rgs_utxo_check_stats(&valid).unwrap();
    assert_eq!(projected.get("ignored_future_field"), None);
    assert_eq!(
        projected.get("utxo_mass_spend_breaker_tripped"),
        Some(&JsonValue::Bool(true))
    );
    assert_eq!(
        projected.get("utxo_breaker_observed_absent"),
        Some(&JsonValue::Int(12))
    );
    assert_eq!(
        projected.get("utxo_last_tip_height"),
        Some(&JsonValue::Null)
    );

    let bad_height = json(
        r#"{
          "reference_timestamp": 1,
          "utxo_check_enabled": true,
          "utxo_check_degraded": false,
          "utxo_mass_spend_breaker_tripped": false,
          "utxo_breaker_observed_absent": 0,
          "utxo_excluded_channels": 0,
          "utxo_absent_grace_channels": 0,
          "utxo_unchecked_channels": 0,
          "utxo_needs_backfill_channels": 0,
          "utxo_requests": 0,
          "utxo_backfill_blocks": 0,
          "utxo_txid_refresh_blocks": 0,
          "utxo_check_duration_ms": 0,
          "utxo_last_tip_height": "100"
        }"#,
    );
    assert_eq!(
        rgs_utxo_check_stats(&bad_height),
        Err("utxo_last_tip_height")
    );
}

#[test]
fn the_table_warns_when_rgs_utxo_check_degrades_or_breaker_trips() {
    let make = |degraded: bool, breaker: bool, absent: u64| Report {
        units: Vec::new(),
        checks: Vec::new(),
        services: vec![Networks {
            kind: "rgs".into(),
            networks: vec![(
                "regtest".into(),
                vec![(
                    "utxo_check_stats".into(),
                    object([
                        ("utxo_check_degraded", JsonValue::Bool(degraded)),
                        ("utxo_mass_spend_breaker_tripped", JsonValue::Bool(breaker)),
                        (
                            "utxo_breaker_observed_absent",
                            JsonValue::Int(absent.into()),
                        ),
                    ]),
                )],
            )],
        }],
        wireguard_routes: None,
    };
    assert!(table(&make(true, false, 0)).contains(
        "\nrgs regtest warning: UTXO spentness check degraded; see journalctl -u rgs-regtest"
    ));
    assert!(table(&make(false, true, 12)).contains(
        "\nrgs regtest warning: UTXO mass-spend breaker tripped (observed_absent=12); inspect journalctl -u rgs-regtest and utxo_max_new_absent_pct"
    ));
    assert!(table(&make(true, true, 15)).contains(
        "\nrgs regtest warning: UTXO spentness check degraded (mass-spend breaker tripped, observed_absent=15); inspect journalctl -u rgs-regtest and utxo_max_new_absent_pct"
    ));
    assert!(!table(&make(false, false, 0)).contains("warning:"));
}

#[test]
fn route_overlap_warnings_and_errors_keep_health_and_readiness_true() {
    let overlap = RouteOverlap {
        unit: "tender-stack-relay-wg.service".into(),
        interface: "wg-relay".into(),
        label: "tunnel address".into(),
        address: std::net::Ipv4Addr::new(10, 100, 0, 1),
        route_dev: Some("lan0".into()),
        kind: crate::routes::OverlapKind::OnLinkSubnet {
            prefix: "10.100.0.0/24".into(),
        },
        options: "services.tender-stack.relay.tunnel.address".into(),
    };
    let rep = Report {
        units: Vec::new(),
        checks: Vec::new(),
        services: Vec::new(),
        wireguard_routes: Some(Ok(vec![overlap])),
    };
    assert!(rep.healthy());
    assert!(rep.ready());
    let expected_warning = "route warning: tender-stack-relay-wg.service (wg-relay): tunnel address 10.100.0.1 overlaps existing on-link route 10.100.0.0/24 on lan0; change services.tender-stack.relay.tunnel.address and rebuild.";
    assert!(table(&rep).contains(expected_warning), "{}", table(&rep));
    assert!(
        table_ready(&rep).contains(expected_warning),
        "{}",
        table_ready(&rep)
    );
    let parsed = json(&render_json(&rep));
    assert_eq!(parsed.get("healthy"), Some(&JsonValue::Bool(true)));
    assert_eq!(parsed.get("ready"), Some(&JsonValue::Bool(true)));
    let overlaps = parsed
        .get("route_overlaps")
        .and_then(JsonValue::as_array)
        .unwrap();
    assert_eq!(overlaps.len(), 1);
    assert_eq!(
        overlaps[0].get("route_dst").and_then(JsonValue::as_str),
        Some("10.100.0.0/24")
    );
    assert_eq!(
        overlaps[0].get("route_dev").and_then(JsonValue::as_str),
        Some("lan0")
    );

    let failed = Report {
        units: Vec::new(),
        checks: Vec::new(),
        services: Vec::new(),
        wireguard_routes: Some(Err(ProbeError::Spawn {
            tool: "ip".into(),
            cause: "missing".into(),
        })),
    };
    assert!(failed.healthy());
    assert!(failed.ready());
    assert!(
        table(&failed).contains(
            "route warning: failed to check WireGuard route overlaps: ip: missing; run ip -4 route show to inspect routes manually."
        )
    );
    let failed_json = json(&render_json(&failed));
    assert_eq!(failed_json.get("route_overlaps"), Some(&JsonValue::Null));
    assert_eq!(
        failed_json
            .get("route_overlaps_error")
            .and_then(JsonValue::as_str),
        Some("ip: missing")
    );
}

fn report() -> Report {
    Report {
        units: vec![UnitStatus {
            unit: "rgs-regtest.service".into(),
            service: None,
            reason: None,
            shown: Ok(props(&[
                ("LoadState", "loaded"),
                ("ActiveState", "active"),
                ("SubState", "running"),
            ])),
        }],
        checks: vec![
            CheckStatus {
                unit: "a.service".into(),
                timer: "a.timer".into(),
                verdict: CheckVerdict::Unhealthy(Reason::SystemctlError),
                last_trigger_monotonic: Some(u64::MAX),
                shown: Err(timed_out()),
            },
            CheckStatus {
                unit: "b.service".into(),
                timer: "b.timer".into(),
                verdict: CheckVerdict::Skipped,
                last_trigger_monotonic: Some(50),
                shown: Ok(props(&[
                    ("LoadState", "loaded"),
                    ("ActiveState", "inactive"),
                    ("SubState", "dead"),
                    ("Result", "success"),
                ])),
            },
        ],
        services: vec![
            Networks {
                kind: "rgs".into(),
                networks: vec![(
                    "regtest".into(),
                    vec![
                        ("age_seconds".into(), JsonValue::Int(-4)),
                        ("note".into(), string("a\"\n")),
                    ],
                )],
            },
            Networks {
                kind: "fulcrum".into(),
                networks: vec![("regtest".into(), Vec::new())],
            },
        ],
        wireguard_routes: None,
    }
}

#[test]
fn the_table_aligns_units_and_omits_services_without_facts() {
    let expected = [
        "UNIT                 STATE     HEALTH",
        "rgs-regtest.service  active    ok",
        "a.service            unknown   systemctl_error",
        "b.service            inactive  skipped",
        r#"rgs regtest: {"age_seconds": -4, "note": "a\"\n"}"#,
    ];
    assert_eq!(table(&report()), expected.join("\n"));
}

#[test]
fn the_json_report_has_every_member_in_order() {
    let expected = r#"{
  "healthy": false,
  "ready": false,
  "not_ready": [
    {
      "subject": "a.service",
      "code": "check_unhealthy",
      "detail": "check is systemctl_error"
    },
    {
      "subject": "rgs regtest",
      "code": "missing_fact",
      "detail": "missing expected fact update_time"
    }
  ],
  "units": [
    {
      "unit": "rgs-regtest.service",
      "healthy": true,
      "reason": null,
      "load_state": "loaded",
      "active_state": "active",
      "sub_state": "running",
      "result": null
    }
  ],
  "checks": [
    {
      "unit": "a.service",
      "timer": "a.timer",
      "healthy": false,
      "state": "unhealthy",
      "reason": "systemctl_error",
      "last_trigger_monotonic": 18446744073709551615,
      "error": "systemctl: no answer in 5 s"
    },
    {
      "unit": "b.service",
      "timer": "b.timer",
      "healthy": true,
      "state": "skipped",
      "reason": null,
      "last_trigger_monotonic": 50,
      "load_state": "loaded",
      "active_state": "inactive",
      "sub_state": "dead",
      "result": "success"
    }
  ],
  "services": {
    "rgs": {
      "regtest": {
        "age_seconds": -4,
        "note": "a\"\n"
      }
    },
    "fulcrum": {
      "regtest": {}
    }
  }
}"#;
    assert_eq!(render_json(&report()), expected);
}

#[test]
fn an_empty_report_is_healthy() {
    let empty = Report {
        units: Vec::new(),
        checks: Vec::new(),
        services: Vec::new(),
        wireguard_routes: None,
    };
    assert_eq!(
        render_json(&empty),
        "{\n  \"healthy\": true,\n  \"ready\": true,\n  \"not_ready\": [],\n  \"units\": [],\n  \"checks\": [],\n  \"services\": {}\n}"
    );
    assert_eq!(table_ready(&empty), "UNIT  STATE  HEALTH\nreadiness: ready");
}

fn active_unit(unit: &str, service: Option<Service>) -> UnitStatus {
    UnitStatus {
        unit: unit.into(),
        service,
        reason: None,
        shown: Ok(props(&[
            ("LoadState", "loaded"),
            ("ActiveState", "active"),
            ("SubState", "running"),
        ])),
    }
}

fn svc(network: &str, kind: Kind) -> Option<Service> {
    Some(Service {
        network: network.into(),
        kind,
    })
}

fn synced_full_stack_report() -> Report {
    Report {
        units: vec![
            active_unit(
                "bitcoind-mutinynet.service",
                svc(
                    "mutinynet",
                    Kind::Bitcoind {
                        cli: "/bin/b".into(),
                    },
                ),
            ),
            active_unit(
                "esplora-mutinynet.service",
                svc(
                    "mutinynet",
                    Kind::Esplora {
                        url: "http://127.0.0.1:3003".into(),
                    },
                ),
            ),
            active_unit(
                "rgs-mutinynet.service",
                svc(
                    "mutinynet",
                    Kind::Rgs {
                        update_time: "/var/lib/rgs-mutinynet/symlinks/update_time.txt".into(),
                        max_age_secs: Some(14_400),
                        snapshot_stats: None,
                        utxo_check_stats: None,
                    },
                ),
            ),
            active_unit(
                "vss-server-mutinynet.service",
                svc("mutinynet", Kind::VssServer { pgbackrest: None }),
            ),
            active_unit(
                "ldk-server-mutinynet.service",
                svc(
                    "mutinynet",
                    Kind::LdkServer {
                        cli: "/bin/l".into(),
                        funding_coins: false,
                        utxo_pool_status_file: None,
                        utxo_pool_interval_secs: None,
                    },
                ),
            ),
            active_unit(
                "fulcrum-mutinynet.service",
                svc("mutinynet", Kind::Other("fulcrum".into())),
            ),
        ],
        checks: vec![CheckStatus {
            unit: "tender-stack-utxo-pool-mutinynet.service".into(),
            timer: "tender-stack-utxo-pool-mutinynet.timer".into(),
            verdict: CheckVerdict::Skipped,
            last_trigger_monotonic: Some(10),
            shown: service(&[]),
        }],
        services: vec![
            Networks {
                kind: "bitcoind".into(),
                networks: vec![(
                    "mutinynet".into(),
                    vec![
                        ("chain".into(), string("signet")),
                        ("blocks".into(), JsonValue::Int(1000)),
                        ("headers".into(), JsonValue::Int(1000)),
                        ("initial_block_download".into(), JsonValue::Bool(false)),
                    ],
                )],
            },
            Networks {
                kind: "esplora".into(),
                networks: vec![(
                    "mutinynet".into(),
                    vec![("tip_height".into(), JsonValue::Int(999))],
                )],
            },
            Networks {
                kind: "rgs".into(),
                networks: vec![(
                    "mutinynet".into(),
                    vec![
                        ("update_time".into(), JsonValue::Int(1_700_000_000)),
                        ("age_seconds".into(), JsonValue::Int(3_600)),
                        ("freshness_result".into(), string("success")),
                    ],
                )],
            },
            Networks {
                kind: "vss-server".into(),
                networks: vec![("mutinynet".into(), vec![("backup".into(), JsonValue::Null)])],
            },
            Networks {
                kind: "ldk-server".into(),
                networks: vec![(
                    "mutinynet".into(),
                    vec![
                        (
                            "node".into(),
                            object([
                                ("node_id", string("02aa")),
                                ("best_block_height", JsonValue::Int(1001)),
                            ]),
                        ),
                        ("channels".into(), object([("count", JsonValue::Int(1))])),
                        (
                            "balances".into(),
                            object([("total_lightning_balance_sats", JsonValue::Int(0))]),
                        ),
                        (
                            "utxo_pool".into(),
                            object([
                                ("skipped", JsonValue::Bool(true)),
                                ("reason", string("unit condition not met")),
                            ]),
                        ),
                    ],
                )],
            },
            Networks {
                kind: "fulcrum".into(),
                networks: vec![("mutinynet".into(), Vec::new())],
            },
        ],
        wireguard_routes: None,
    }
}

#[test]
fn readiness_accepts_synced_stack_within_one_block_lag_and_skipped_checks() {
    let rep = synced_full_stack_report();
    assert!(rep.healthy());
    assert_eq!(rep.readiness(), Readiness { issues: Vec::new() });
    assert!(rep.ready());
    assert!(table_ready(&rep).ends_with("\nreadiness: ready"));
}

#[test]
fn readiness_reports_bitcoind_ibd_and_syncing() {
    let mut ibd = synced_full_stack_report();
    ibd.services[0].networks[0].1 = vec![
        ("chain".into(), string("signet")),
        ("blocks".into(), JsonValue::Int(1000)),
        ("headers".into(), JsonValue::Int(1200)),
        ("initial_block_download".into(), JsonValue::Bool(true)),
    ];
    assert_eq!(
        ibd.readiness().issues,
        vec![ReadinessIssue::BitcoindIbd {
            network: "mutinynet".into(),
            blocks: 1000,
            headers: 1200,
        }]
    );
    let rendered = table_ready(&ibd);
    assert!(rendered.contains("readiness: not ready\n"), "{rendered}");
    assert!(
        rendered.contains(
            "  - bitcoind mutinynet: initial block download in progress (blocks 1000/1200)"
        ),
        "{rendered}"
    );

    let mut syncing = synced_full_stack_report();
    syncing.services[0].networks[0].1 = vec![
        ("chain".into(), string("signet")),
        ("blocks".into(), JsonValue::Int(1000)),
        ("headers".into(), JsonValue::Int(1005)),
        ("initial_block_download".into(), JsonValue::Bool(false)),
    ];
    assert_eq!(
        syncing.readiness().issues,
        vec![ReadinessIssue::BitcoindSyncing {
            network: "mutinynet".into(),
            blocks: 1000,
            headers: 1005,
        }]
    );
}

#[test]
fn readiness_reports_esplora_and_ldk_tip_lag_and_accepts_remote_bitcoind() {
    let mut lagging = synced_full_stack_report();
    lagging.services[1].networks[0].1 = vec![("tip_height".into(), JsonValue::Int(998))];
    lagging.services[4].networks[0].1[0] = (
        "node".into(),
        object([
            ("node_id", string("02aa")),
            ("best_block_height", JsonValue::Int(1002)),
        ]),
    );
    assert_eq!(
        lagging.readiness().issues,
        vec![
            ReadinessIssue::EsploraSyncing {
                network: "mutinynet".into(),
                tip_height: 998,
                bitcoind_height: 1000,
            },
            ReadinessIssue::LdkServerSyncing {
                network: "mutinynet".into(),
                best_block_height: 1002,
                bitcoind_height: 1000,
            },
        ]
    );
    assert_eq!(
        lagging.readiness().issues[0].detail(),
        "tip height 998 lags bitcoind 1000 (max lag 1)"
    );
    assert_eq!(
        lagging.readiness().issues[1].detail(),
        "best block height 1002 is ahead of bitcoind 1000 (max lag 1)"
    );

    // Without local bitcoind (remote bitcoind host), reachable Esplora and LDK Server are ready.
    let mut remote = lagging;
    remote.units.remove(0);
    remote.services.remove(0);
    assert!(remote.ready(), "{:?}", remote.readiness());
}

#[test]
fn readiness_checks_rgs_missing_and_stale_with_custom_max_age() {
    let mut missing = synced_full_stack_report();
    missing.services[2].networks[0].1 = vec![
        (
            "error".into(),
            string(
                "/var/lib/rgs-mutinynet/symlinks/update_time.txt: no snapshot yet (initial sync in progress)",
            ),
        ),
        ("freshness_result".into(), string("success")),
    ];
    assert_eq!(
        missing.readiness().issues,
        vec![ReadinessIssue::ProbeError {
            service: "rgs".into(),
            network: "mutinynet".into(),
            probe: None,
            error: "/var/lib/rgs-mutinynet/symlinks/update_time.txt: no snapshot yet (initial sync in progress)".into(),
        }]
    );

    let mut stale = synced_full_stack_report();
    stale.units[2].service = svc(
        "mutinynet",
        Kind::Rgs {
            update_time: "/var/lib/rgs-mutinynet/symlinks/update_time.txt".into(),
            max_age_secs: Some(1_800),
            snapshot_stats: None,
            utxo_check_stats: None,
        },
    );
    stale.services[2].networks[0].1 = vec![
        ("update_time".into(), JsonValue::Int(1_700_000_000)),
        ("age_seconds".into(), JsonValue::Int(1_801)),
        ("freshness_result".into(), string("success")),
    ];
    assert_eq!(
        stale.readiness().issues,
        vec![ReadinessIssue::RgsSnapshotStale {
            network: "mutinynet".into(),
            age_seconds: 1_801,
            max_age_seconds: 1_800,
        }]
    );
    assert_eq!(
        stale.readiness().issues[0].detail(),
        "snapshot age 1801s exceeds max_age 1800s (check rgs-mutinynet.service logs)"
    );
}

#[test]
fn readiness_reports_probe_errors_and_skips_unhealthy_daemon_empty_facts() {
    let mut rep = synced_full_stack_report();
    rep.units[0].reason = Some(Reason::NotActive);
    rep.services[0].networks[0].1.clear();
    rep.services[3].networks[0].1 = vec![(
        "backup".into(),
        object([("error", string("pgbackrest: exit 1: permission denied"))]),
    )];
    rep.services[4].networks[0].1[1] = (
        "channels".into(),
        object([("error", string("ldk-server-cli: exit 1: refused"))]),
    );
    assert_eq!(
        rep.readiness().issues,
        vec![
            ReadinessIssue::UnitUnhealthy {
                unit: "bitcoind-mutinynet.service".into(),
                reason: Reason::NotActive,
            },
            ReadinessIssue::ProbeError {
                service: "vss-server".into(),
                network: "mutinynet".into(),
                probe: Some("backup".into()),
                error: "pgbackrest: exit 1: permission denied".into(),
            },
            ReadinessIssue::ProbeError {
                service: "ldk-server".into(),
                network: "mutinynet".into(),
                probe: Some("channels".into()),
                error: "ldk-server-cli: exit 1: refused".into(),
            },
        ]
    );
    let rendered = table_ready(&rep);
    assert!(
        rendered.contains(
            "hint: if a probe failed on permissions, re-run as root (sudo tender-stack status --ready)"
        ),
        "{rendered}"
    );
}
