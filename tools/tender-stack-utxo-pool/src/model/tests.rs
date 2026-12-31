//! Spec: specs/deployment-and-bootstrap.md: pure core tests for `tender-stack utxo-pool`.

use super::*;

fn json(text: &str) -> JsonValue {
    JsonValue::parse(text).expect(text)
}

#[test]
fn skip_reason_blocked_classification() {
    for reason in [
        "SufficientUtxos",
        "PendingSplitInFlight",
        "UnknownFutureReason",
    ] {
        assert!(!SkipReason::parse(reason).is_blocked(), "{reason}");
    }
    for reason in [
        "FeeRateExceedsCap",
        "TotalFeeExceedsCap",
        "DailyFeeBudgetExceeded",
        "ReservePreservationBlocksSplit",
        "InsufficientOversizedCoins",
        "LastConfirmedCoinProtected",
    ] {
        assert!(SkipReason::parse(reason).is_blocked(), "{reason}");
    }
}

#[test]
fn base_url_rejects_scheme_and_whitespace() {
    assert_eq!(validate_base_url("127.0.0.1:33536"), Ok(()));
    assert_eq!(validate_base_url("[::1]:33536"), Ok(()));
    assert!(matches!(
        validate_base_url("https://127.0.0.1:33536"),
        Err(Error::InvalidBaseUrl { .. })
    ));
    assert!(matches!(
        validate_base_url("http://127.0.0.1:33536"),
        Err(Error::InvalidBaseUrl { .. })
    ));
    assert!(matches!(
        validate_base_url(""),
        Err(Error::InvalidBaseUrl { .. })
    ));
    assert!(matches!(
        validate_base_url("127.0.0.1:33536 extra"),
        Err(Error::InvalidBaseUrl { .. })
    ));
}

#[test]
fn manifest_cli_resolution_handles_single_multi_and_missing() {
    let p = Path::new("/etc/tender-stack/status.json");
    let single = r#"{"daemons":[
        {"unit":"bitcoind-regtest.service","kind":"bitcoind","network":"regtest","cli":"/bin/btc"},
        {"unit":"ldk-server-regtest.service","kind":"ldk-server","network":"regtest","cli":"/bin/ldk-regtest"}
    ]}"#;
    assert_eq!(
        resolve_manifest_cli(p, single, None),
        Ok(("regtest".into(), PathBuf::from("/bin/ldk-regtest")))
    );
    assert_eq!(
        resolve_manifest_cli(p, single, Some("regtest")),
        Ok(("regtest".into(), PathBuf::from("/bin/ldk-regtest")))
    );
    assert!(matches!(
        resolve_manifest_cli(p, single, Some("mutinynet")),
        Err(Error::UnknownNetwork { requested, available, .. })
            if requested == "mutinynet" && available == vec!["regtest"]
    ));

    let multi = r#"{"daemons":[
        {"unit":"ldk-server-regtest.service","kind":"ldk-server","network":"regtest","cli":"/bin/ldk-regtest"},
        {"unit":"ldk-server-mutinynet.service","kind":"ldk-server","network":"mutinynet","cli":"/bin/ldk-mutinynet"}
    ]}"#;
    assert!(matches!(
        resolve_manifest_cli(p, multi, None),
        Err(Error::AmbiguousNetwork { networks, .. })
            if networks == vec!["regtest", "mutinynet"]
    ));
    assert_eq!(
        resolve_manifest_cli(p, multi, Some("mutinynet")),
        Ok(("mutinynet".into(), PathBuf::from("/bin/ldk-mutinynet")))
    );

    let none = r#"{"daemons":[{"unit":"nginx.service"}]}"#;
    assert!(matches!(
        resolve_manifest_cli(p, none, None),
        Err(Error::NoLdkServer { .. })
    ));
}

#[test]
fn cli_args_use_macaroon_file_and_place_global_flags_before_subcommand() {
    let target = DirectTarget {
        cli_bin: PathBuf::from("/nix/store/x/bin/ldk-server-cli"),
        base_url: Some("127.0.0.1:13536".into()),
        macaroon_file: Some(PathBuf::from("/run/credentials/unit/macaroon")),
        tls_cert: Some(PathBuf::from("/run/credentials/unit/tls-cert")),
        config: None,
    };
    let (bin, args) = build_cli_args(
        &target,
        &Mode::Split {
            dry_run: true,
            max_fee_rate_sat_per_vb: Some(15),
            max_total_fee_sats: Some(20_000),
            max_outputs: Some(8),
            status_file: None,
        },
    );
    assert_eq!(bin, PathBuf::from("/nix/store/x/bin/ldk-server-cli"));
    let strings: Vec<String> = args.into_iter().map(|a| a.into_string().unwrap()).collect();
    assert_eq!(
        strings,
        vec![
            "--base-url",
            "127.0.0.1:13536",
            "--macaroon-file",
            "/run/credentials/unit/macaroon",
            "--tls-cert",
            "/run/credentials/unit/tls-cert",
            "split-utxos",
            "--dry-run",
            "--max-fee-rate-sat-per-vb",
            "15",
            "--max-total-fee-sats",
            "20000",
            "--max-outputs",
            "8",
        ]
    );
    assert!(!strings.iter().any(|s| s == "--macaroon" || s == "-m"));

    let (_, inspect_args) = build_cli_args(
        &target,
        &Mode::Inspect {
            min_utxo_sats: Some(500_000),
        },
    );
    let inspect_strings: Vec<String> = inspect_args
        .into_iter()
        .map(|a| a.into_string().unwrap())
        .collect();
    assert_eq!(
        inspect_strings[6..],
        ["get-funding-coins", "--min-utxo-sats", "500000"]
    );
}

#[test]
fn parses_and_renders_inspect_and_split_outcomes() {
    let coins_val = json(
        r#"{
          "confirmed_unlocked_sats": 2000000,
          "confirmed_unlocked_count": 4,
          "confirmed_unlocked_largest_sats": 500000,
          "confirmed_unlocked_count_at_least_min": 4,
          "splittable_oversized_count": 0,
          "unconfirmed_change_sats": 100000,
          "total_anchor_channels_reserve_sats": 25000,
          "active_lsps2_buy_reservations_count": 1,
          "active_lsps2_buy_reservations_sats": 200000,
          "onchain_payment_fee_rate_sat_per_kwu": 2500,
          "pending_self_split_txid": "aa11",
          "pending_self_split_age_blocks": 2,
          "pending_self_split_age_secs": 120,
          "rolling_24h_split_fees_sats": 1500,
          "oldest_signed_unnegotiated_splice_age_secs": 45
        }"#,
    );
    let coins = parse_funding_coins(&coins_val).unwrap();
    let inspect_text = render_inspect_text(&coins);
    assert!(
        inspect_text.contains("Confirmed unlocked: 4 coins, 2000000 sat (largest: 500000 sat)")
    );
    assert!(inspect_text.contains("On-chain fee rate: 2500 sat/kWu (10.0 sat/vB)"));
    assert!(inspect_text.contains("Pending self-split: aa11 (age: 2 blocks, 120 s)"));
    assert!(inspect_text.contains("Oldest signed unnegotiated splice: 45 s"));
    let inspect_json = json(&render_inspect_json(&coins));
    assert_eq!(inspect_json.get("ok"), Some(&JsonValue::Bool(true)));
    assert_eq!(
        inspect_json
            .get("funding_coins")
            .and_then(|f| f.get("confirmed_unlocked_count")),
        Some(&JsonValue::Int(4))
    );

    let broadcast = parse_split_outcome(&json(
        r#"{
          "txid": "deadbeef",
          "dry_run": false,
          "skipped": false,
          "outputs_created": 6,
          "eligible_outputs_created": 5,
          "inputs_consumed": 1,
          "fee_sats": 1200,
          "fee_rate_sat_per_kwu": 253,
          "confirmed_utxos_before": 1,
          "used_last_coin_opt_in": true
        }"#,
    ))
    .unwrap();
    let btext = render_split_text(&broadcast);
    assert!(btext.contains("BROADCAST: self-split transaction deadbeef"));
    assert!(btext.contains("allow_split_last_confirmed_coin"));
    let status_doc = json(&status_file_json(&broadcast, 1_700_000_000));
    assert_eq!(status_doc.get("version"), Some(&JsonValue::Int(1)));
    assert_eq!(
        status_doc.get("timestamp_unix_secs"),
        Some(&JsonValue::Int(1_700_000_000))
    );
    assert_eq!(status_doc.get("blocked"), Some(&JsonValue::Bool(false)));
    assert_eq!(
        status_doc.get("txid").and_then(JsonValue::as_str),
        Some("deadbeef")
    );

    let dry = parse_split_outcome(&json(
        r#"{
          "txid": null,
          "dry_run": true,
          "skipped": false,
          "outputs_created": 6,
          "eligible_outputs_created": 5,
          "inputs_consumed": 1,
          "fee_sats": 1200,
          "fee_rate_sat_per_kwu": 253,
          "confirmed_utxos_before": 2,
          "used_last_coin_opt_in": false
        }"#,
    ))
    .unwrap();
    let dtext = render_split_text(&dry);
    assert!(dtext.contains("DRY RUN (no transaction signed or broadcast)"));
    assert!(dtext.contains("Re-run without --dry-run"));

    let skipped_blocked = parse_split_outcome(&json(
        r#"{
          "dry_run": false,
          "skipped": true,
          "skip_reason": "FeeRateExceedsCap",
          "detail": "current feerate 40 sat/vB exceeds cap 25 sat/vB",
          "outputs_created": 0,
          "eligible_outputs_created": 0,
          "inputs_consumed": 0,
          "fee_sats": 0,
          "fee_rate_sat_per_kwu": 0,
          "confirmed_utxos_before": 2,
          "used_last_coin_opt_in": false
        }"#,
    ))
    .unwrap();
    assert!(skipped_blocked.is_blocked());
    let stext = render_split_text(&skipped_blocked);
    assert!(stext.contains("SKIPPED (FeeRateExceedsCap)"));
    assert!(stext.contains("Status: this run could not replenish the pool."));
    assert!(!stext.contains("tender_stack_lsps2_utxo_pool_blocked"));
    let sdoc = json(&status_file_json(&skipped_blocked, 1_700_000_001));
    assert_eq!(sdoc.get("blocked"), Some(&JsonValue::Bool(true)));
    assert_eq!(
        sdoc.get("skip_reason").and_then(JsonValue::as_str),
        Some("FeeRateExceedsCap")
    );

    let status_err = Error::StatusFileIo {
        operation: "write",
        path: PathBuf::from("/tmp/last-run.json"),
        cause: "permission denied".into(),
        outcome: Some(Box::new(broadcast)),
    };
    let err_doc = json(&render_error_json(&status_err));
    assert_eq!(err_doc.get("ok"), Some(&JsonValue::Bool(false)));
    assert_eq!(
        err_doc.get("error_kind").and_then(JsonValue::as_str),
        Some("status_file")
    );
    assert!(status_err.may_have_broadcast());
    assert_eq!(
        err_doc.get("may_have_broadcast"),
        Some(&JsonValue::Bool(true))
    );
    assert_eq!(
        err_doc
            .get("outcome")
            .and_then(|o| o.get("txid"))
            .and_then(JsonValue::as_str),
        Some("deadbeef")
    );

    let dry_status_err = Error::StatusFileIo {
        operation: "write",
        path: PathBuf::from("/tmp/last-run.json"),
        cause: "permission denied".into(),
        outcome: Some(Box::new(dry)),
    };
    assert!(!dry_status_err.may_have_broadcast());
    let dry_err_doc = json(&render_error_json(&dry_status_err));
    assert_eq!(
        dry_err_doc.get("may_have_broadcast"),
        Some(&JsonValue::Bool(false))
    );

    let skipped_status_err = Error::StatusFileIo {
        operation: "write",
        path: PathBuf::from("/tmp/last-run.json"),
        cause: "permission denied".into(),
        outcome: Some(Box::new(skipped_blocked)),
    };
    assert!(!skipped_status_err.may_have_broadcast());
}

#[test]
fn exit_broadcast_classification_distinguishes_local_refusals_from_uncertain_failures() {
    for (code, stderr) in [
        (
            1,
            "ldk-server-cli-regtest: run as root or ldk-server-regtest\n",
        ),
        (
            1,
            "Failed to read macaroon file /missing: No such file or directory\n",
        ),
        (
            1,
            "TLS cert path not provided. Use --tls-cert or ensure config file exists\n",
        ),
        (2, "error: unexpected argument '--bogus'\n"),
        (
            1,
            "Error (Invalid Request): UTXO splitting is disabled: [wallet.utxo_split].enabled = false in server config.\n",
        ),
        (
            1,
            "bash: warning: setlocale: LC_ALL: cannot change locale\nError (Invalid Request): UTXO splitting is disabled: [wallet.utxo_split].enabled = false in server config.\n",
        ),
        (
            1,
            "Error (Invalid Request): max_fee_rate_sat_per_vb exceeds server policy\n",
        ),
        (1, "Error (Authentication Error): invalid macaroon\n"),
        (1, "Error (Permission Denied): missing onchain:split\n"),
    ] {
        assert!(
            !exit_may_have_broadcast(true, code, stderr),
            "expected pre-broadcast refusal for code={code} stderr={stderr:?}"
        );
    }

    for (code, stderr) in [
        (
            1,
            "Error (Internal Server Error): Failed to persist data.\n",
        ),
        (
            1,
            "bash: warning: setlocale: LC_ALL: cannot change locale\nError (Internal Server Error): Failed to persist data.\n",
        ),
        (1, "Error (Internal Error): connection closed\n"),
        (1, "Error serializing response (...) to JSON: invalid\n"),
        (1, ""),
        (1, "   \n"),
        (-9, "ldk-server-cli-regtest: killed\n"),
        (101, "thread 'main' panicked at src/main.rs:1:1:\nboom\n"),
        (1, "thread 'main' panicked at src/main.rs:1:1:\nboom\n"),
    ] {
        assert!(
            exit_may_have_broadcast(true, code, stderr),
            "expected uncertain broadcast for code={code} stderr={stderr:?}"
        );
        assert!(
            !exit_may_have_broadcast(false, code, stderr),
            "read-only mode must never report uncertain broadcast"
        );
    }

    assert_eq!(
        select_error_line(
            "bash: warning: setlocale: LC_ALL: cannot change locale\nError (Internal Server Error): Failed to persist data.\n"
        ),
        Some("Error (Internal Server Error): Failed to persist data.")
    );
    assert_eq!(
        select_error_line(
            "bash: warning: setlocale: LC_ALL: cannot change locale\nError (Invalid Request): UTXO splitting is disabled: [wallet.utxo_split].enabled = false in server config.\n"
        ),
        Some(
            "Error (Invalid Request): UTXO splitting is disabled: [wallet.utxo_split].enabled = false in server config."
        )
    );
    assert_eq!(
        select_error_line(
            "/nix/store/x-bash/bin/bash: warning: setlocale: LC_ALL: cannot change locale (xx_YY.UTF-8)\nldk-server-cli-regtest: run as root or ldk-server-regtest\n"
        ),
        Some("ldk-server-cli-regtest: run as root or ldk-server-regtest")
    );
    assert_eq!(
        select_error_line(
            "bash: warning: setlocale: LC_ALL: cannot change locale\nFailed to read macaroon file /missing\n"
        ),
        Some("Failed to read macaroon file /missing")
    );
}

#[test]
fn error_messages_include_actionable_recovery_hints() {
    let spawn = Error::CliSpawn {
        cli: PathBuf::from("ldk-server-cli"),
        cause: "No such file or directory".into(),
    }
    .to_string();
    assert!(
        spawn.contains("--cli-bin /run/current-system/sw/bin/ldk-server-cli-<network>"),
        "{spawn}"
    );

    let disabled = Error::CliExit {
        cli: PathBuf::from("/bin/ldk-server-cli"),
        code: 1,
        stderr: "Error (Invalid Request): UTXO splitting is disabled: [wallet.utxo_split].enabled = false in server config.".into(),
        may_have_broadcast: false,
    }
    .to_string();
    assert!(
        disabled.contains("enable [utxo_pool] in tender-stack.toml")
            && !disabled.contains("may still have broadcast"),
        "{disabled}"
    );

    for uncertain in [
        Error::CliExit {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            code: 1,
            stderr: "Error (Internal Server Error): Failed to persist data.".into(),
            may_have_broadcast: true,
        },
        Error::CliTimedOut {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            timeout_secs: 25,
            may_have_broadcast: true,
        },
        Error::CliIo {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            cause: "broken pipe".into(),
            may_have_broadcast: true,
        },
        Error::CliNotUtf8 {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            may_have_broadcast: true,
        },
        Error::CliBadJson {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            detail: "unexpected EOF".into(),
            may_have_broadcast: true,
        },
    ] {
        assert!(uncertain.may_have_broadcast());
        let msg = uncertain.to_string();
        assert!(
            msg.contains("may still have broadcast")
                && msg.contains("tender-stack utxo-pool --inspect"),
            "{msg}"
        );
        let doc = json(&render_error_json(&uncertain));
        assert_eq!(doc.get("may_have_broadcast"), Some(&JsonValue::Bool(true)));
    }

    for read_only in [
        Error::CliExit {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            code: 1,
            stderr: "Error (Internal Server Error): Failed to persist data.".into(),
            may_have_broadcast: false,
        },
        Error::CliTimedOut {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            timeout_secs: 25,
            may_have_broadcast: false,
        },
        Error::CliIo {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            cause: "broken pipe".into(),
            may_have_broadcast: false,
        },
        Error::CliNotUtf8 {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            may_have_broadcast: false,
        },
        Error::CliBadJson {
            cli: PathBuf::from("/bin/ldk-server-cli"),
            detail: "unexpected EOF".into(),
            may_have_broadcast: false,
        },
    ] {
        assert!(!read_only.may_have_broadcast());
        let msg = read_only.to_string();
        assert!(!msg.contains("broadcast"), "{msg}");
        let doc = json(&render_error_json(&read_only));
        assert_eq!(doc.get("may_have_broadcast"), Some(&JsonValue::Bool(false)));
    }

    let no_coins = SplitOutcome::Skipped {
        dry_run: false,
        reason: SkipReason::InsufficientOversizedCoins,
        detail: "no oversized coin".into(),
        confirmed_utxos_before: 0,
    };
    let no_coins_text = render_split_text(&no_coins);
    assert!(
        no_coins_text.contains("deposit a larger confirmed coin or lower target_utxo_sats"),
        "{no_coins_text}"
    );
}
