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
    };
    assert_eq!(
        render_json(&empty),
        "{\n  \"healthy\": true,\n  \"units\": [],\n  \"checks\": [],\n  \"services\": {}\n}"
    );
}
