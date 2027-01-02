//! Spec: specs/deployment-and-bootstrap.md: the shell's own failures: commands, the Esplora request and the update time.

use std::net::TcpListener;

use super::*;

const SHORT: Duration = Duration::from_millis(500);

fn sh(script: &str, deadline: Duration) -> Result<String, ProbeError> {
    run_within(Path::new("/bin/sh"), &["-c", script], deadline)
}

#[test]
fn failed_commands() {
    assert!(matches!(
        run(Path::new("/nonexistent/tool"), &[]),
        Err(ProbeError::Spawn { tool, .. }) if tool == "tool"
    ));
    let failed = sh("echo why >&2; echo more >&2; exit 3", TIMEOUT).unwrap_err();
    assert_eq!(failed.to_string(), "sh: exit 3: why");
    assert_eq!(
        sh("exit 1", TIMEOUT).unwrap_err().to_string(),
        "sh: exit 1: no error output"
    );
    assert_eq!(
        sh("kill -9 $$", TIMEOUT).unwrap_err().to_string(),
        "sh: exit -9: no error output"
    );
    assert_eq!(
        sh("printf '\\377'", TIMEOUT),
        Err(ProbeError::NotUtf8 { tool: "sh".into() })
    );
    assert!(matches!(
        run_json(Path::new("/bin/sh"), &["-c", "echo nope"]),
        Err(ProbeError::NotJson { tool, .. }) if tool == "sh"
    ));
    assert_eq!(sh("echo out", TIMEOUT), Ok("out\n".into()));
}

#[test]
fn a_command_past_its_deadline_is_killed() {
    let timed_out = Err(ProbeError::TimedOut { tool: "sh".into() });
    let started = Instant::now();
    assert_eq!(sh("exec sleep 30", SHORT), timed_out);
    // The child closes its pipes and keeps running.
    assert_eq!(sh("exec >&- 2>&-; exec sleep 30", SHORT), timed_out);
    // A grandchild keeps the pipes open after the child exits.
    assert_eq!(sh("sleep 3 &", SHORT), timed_out);
    assert!(started.elapsed() < Duration::from_secs(10));
}

/// Answers one request with `response`, holding the connection open after it where `hold`.
fn serve(
    address: &str,
    response: &'static str,
    hold: bool,
) -> (String, thread::JoinHandle<String>) {
    let listener = TcpListener::bind(address).unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut request = Vec::new();
        let mut chunk = [0; 256];
        while !request.ends_with(b"\r\n\r\n") {
            let read = stream.read(&mut chunk).unwrap();
            assert_ne!(read, 0, "request cut short");
            request.extend_from_slice(&chunk[..read]);
        }
        stream.write_all(response.as_bytes()).unwrap();
        if hold {
            // Returns when the client hangs up.
            let _ = stream.read(&mut chunk);
        }
        String::from_utf8(request).unwrap()
    });
    (url, server)
}

fn answered(response: &'static str, hold: bool) -> Result<u64, HttpFailure> {
    let (url, server) = serve("127.0.0.1:0", response, hold);
    let result = fetch_height(&url, SHORT);
    server.join().unwrap();
    result
}

#[test]
fn the_tip_height_is_read_over_ipv4_and_bracketed_ipv6() {
    for address in ["127.0.0.1:0", "[::1]:0"] {
        let (url, server) = serve(address, "HTTP/1.0 200 OK\r\n\r\n812\n", false);
        assert_eq!(esplora_within(&url, SHORT), Ok(812), "{address}");
        let authority = url.strip_prefix("http://").unwrap();
        assert_eq!(
            server.join().unwrap(),
            format!(
                "GET /blocks/tip/height HTTP/1.0\r\nHost: {authority}\r\nConnection: close\r\n\r\n"
            )
        );
    }
}

#[test]
fn a_stated_length_ends_the_response() {
    let response = "HTTP/1.1 200 OK\r\ncontent-length: 3\r\n\r\n812";
    assert_eq!(answered(response, true), Ok(812));
}

#[test]
fn an_answer_that_is_no_height_is_an_error() {
    let cases = [
        (
            "HTTP/1.0 503 Service Unavailable\r\n\r\n812",
            HttpFailure::Status("HTTP/1.0 503 Service Unavailable".into()),
        ),
        (
            "HTTP/1.0 200 OK\r\n\r\nsoon",
            HttpFailure::NotAHeight("soon".into()),
        ),
        (
            "HTTP/1.0 200 OK\r\nContent-Length: 6\r\n\r\n812",
            HttpFailure::Truncated,
        ),
        ("812", HttpFailure::Malformed),
    ];
    for (response, failure) in cases {
        assert_eq!(answered(response, false), Err(failure), "{response:?}");
    }
}

#[test]
fn a_silent_server_times_out() {
    assert_eq!(
        answered("HTTP/1.0 200 OK\r\n\r\n8", true),
        Err(HttpFailure::TimedOut)
    );
}

#[test]
fn a_refused_connection_is_reported() {
    // Not a freed ephemeral port: a child another test forks holds the listener open until it execs.
    let refused = fetch_height("http://127.0.0.1:1", SHORT);
    assert!(
        matches!(
            refused,
            Err(HttpFailure::Connect(io::ErrorKind::ConnectionRefused, _))
        ),
        "{refused:?}"
    );
    assert_eq!(
        fetch_height("https://example.test", SHORT),
        Err(HttpFailure::BadUrl)
    );
}

fn temp_file(name: &str, content: &str) -> std::path::PathBuf {
    let path =
        std::env::temp_dir().join(format!("tender-stack-status-{}-{name}", std::process::id()));
    std::fs::write(&path, content).unwrap();
    path
}

#[test]
fn rgs_reports_the_update_time_and_its_age() {
    let path = temp_file("update-time", "100\n");
    let expected = |age| {
        vec![
            ("update_time".to_owned(), JsonValue::Int(100)),
            ("age_seconds".to_owned(), JsonValue::Int(age)),
        ]
    };
    assert_eq!(rgs_details(&path, None, None, 160), expected(60));
    assert_eq!(rgs_details(&path, None, None, 90), expected(-10));
    std::fs::write(&path, "later").unwrap();
    assert_eq!(
        update_time(&path),
        Err(ProbeError::UpdateTime {
            path: path.clone(),
            cause: "not a timestamp: \"later\"".into()
        })
    );
    std::fs::remove_file(&path).unwrap();
    assert!(matches!(
        update_time(&path),
        Err(ProbeError::UpdateTime { .. })
    ));
}

#[test]
fn rgs_snapshot_stats_omits_not_found_and_reports_parse_and_io_errors() {
    let missing = std::env::temp_dir().join(format!(
        "tender-stack-status-{}-missing.json",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&missing);
    assert_eq!(snapshot_stats_details(&missing), None);

    let malformed = temp_file("bad-stats.json", "{not-json");
    let err = snapshot_stats_details(&malformed).unwrap();
    assert!(
        err.get("error")
            .and_then(JsonValue::as_str)
            .is_some_and(|m| m.contains("bad-stats.json")),
        "{err:?}"
    );
    std::fs::remove_file(&malformed).unwrap();

    let incomplete = temp_file("incomplete-stats.json", "{}");
    let err = snapshot_stats_details(&incomplete).unwrap();
    assert!(
        err.get("error")
            .and_then(JsonValue::as_str)
            .is_some_and(
                |m| m.contains("incomplete-stats.json") && m.contains("reference_timestamp")
            ),
        "{err:?}"
    );
    std::fs::remove_file(&incomplete).unwrap();

    let dir_path = std::env::temp_dir().join(format!(
        "tender-stack-status-{}-stats-dir",
        std::process::id()
    ));
    let _ = std::fs::create_dir(&dir_path);
    let err = snapshot_stats_details(&dir_path).unwrap();
    assert!(
        err.get("error")
            .and_then(JsonValue::as_str)
            .is_some_and(|m| m.contains("stats-dir")),
        "{err:?}"
    );
    let _ = std::fs::remove_dir(&dir_path);

    let valid = temp_file(
        "good-stats.json",
        r#"{
          "reference_timestamp": 100,
          "max_published_reference": 100,
          "update_time": 105,
          "publish_nonce": 42,
          "pruning_enabled": true,
          "drain_active": false,
          "candidate_channels": 10,
          "kept_channels": 8,
          "max_channels": 8,
          "candidate_nodes": 6,
          "kept_nodes": 5,
          "max_nodes": 5,
          "pinned_nodes_count": 1,
          "pinned_channels": 2,
          "entered_channels": 1,
          "evicted_channels": 0,
          "entered_nodes": 1,
          "evicted_nodes": 0,
          "entered_channels_7d": 3,
          "evicted_channels_7d": 2,
          "entered_nodes_7d": 2,
          "evicted_nodes_7d": 1
        }"#,
    );
    let update = temp_file("stats-update-time", "105\n");
    let facts = rgs_details(&update, Some(&valid), Some(&missing), 120);
    assert_eq!(facts.len(), 3);
    assert_eq!(facts[2].0, "snapshot_stats");
    assert_eq!(facts[2].1.get("kept_channels"), Some(&JsonValue::Int(8)));
    assert_eq!(facts[2].1.get("pinned_channels"), Some(&JsonValue::Int(2)));

    let utxo_bad = temp_file("bad-utxo-stats.json", "{not-json");
    let utxo_err = utxo_check_stats_details(&utxo_bad).unwrap();
    assert!(
        utxo_err
            .get("error")
            .and_then(JsonValue::as_str)
            .is_some_and(|m| m.contains("bad-utxo-stats.json")),
        "{utxo_err:?}"
    );
    std::fs::remove_file(&utxo_bad).unwrap();

    let utxo_valid = temp_file(
        "good-utxo-stats.json",
        r#"{
          "reference_timestamp": 100,
          "utxo_check_enabled": true,
          "utxo_check_degraded": false,
          "utxo_mass_spend_breaker_tripped": false,
          "utxo_breaker_observed_absent": 0,
          "utxo_excluded_channels": 1,
          "utxo_absent_grace_channels": 2,
          "utxo_unchecked_channels": 0,
          "utxo_needs_backfill_channels": 3,
          "utxo_requests": 4,
          "utxo_backfill_blocks": 5,
          "utxo_txid_refresh_blocks": 1,
          "utxo_check_duration_ms": 1234,
          "utxo_last_tip_height": 110
        }"#,
    );
    let utxo_facts = rgs_details(&update, Some(&valid), Some(&utxo_valid), 120);
    assert_eq!(utxo_facts.len(), 4);
    assert_eq!(utxo_facts[3].0, "utxo_check_stats");
    assert_eq!(
        utxo_facts[3].1.get("utxo_excluded_channels"),
        Some(&JsonValue::Int(1))
    );
    assert_eq!(
        utxo_facts[3].1.get("utxo_check_duration_ms"),
        Some(&JsonValue::Int(1234))
    );
    std::fs::remove_file(&utxo_valid).unwrap();
    std::fs::remove_file(&valid).unwrap();
    std::fs::remove_file(&update).unwrap();
}

/// Stands in for systemctl, busctl and every service CLI, logging what it is asked.
fn fake_tool(log: &Path) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    // Copied by a child: a writer's descriptor inherited by another test's fork makes exec fail ETXTBSY.
    let script = format!(
        r#"#!/bin/sh
echo "$*" >> {log}
case "$*" in
  "show stopped.service"*) printf 'LoadState=loaded\nActiveState=failed\n' ;;
  "show rgs-n-freshness-check.service"*) printf 'LoadState=loaded\nActiveState=inactive\nResult=success\nInactiveEnterTimestampMonotonic=9\n' ;;
  show*) printf 'LoadState=loaded\nActiveState=active\n' ;;
  *get-property*) echo '{{"type":"t","data":5}}' ;;
  *) exit 1 ;;
esac
"#,
        log = log.display()
    );
    let source = temp_file("tool.sh", &script);
    let path = source.with_extension("");
    let copied = Command::new("cp").arg(&source).arg(&path).status().unwrap();
    assert!(copied.success());
    std::fs::remove_file(source).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[test]
fn collect_reads_the_timer_first_and_asks_only_healthy_services() {
    let log = temp_file("log", "");
    let tool = fake_tool(&log);
    let daemon = |unit: &str, kind| Daemon {
        unit: unit.into(),
        service: Some(crate::manifest::Service {
            network: "n".into(),
            kind,
        }),
    };
    let report = collect(&Manifest {
        tools: Tools {
            systemctl: tool.clone(),
            busctl: tool.clone(),
        },
        daemons: vec![
            daemon("stopped.service", Kind::Bitcoind { cli: tool.clone() }),
            daemon(
                "rgs.service",
                Kind::Rgs {
                    update_time: "/nonexistent".into(),
                    max_age_secs: None,
                    snapshot_stats: Some("/nonexistent-stats".into()),
                    utxo_check_stats: Some("/nonexistent-utxo-stats".into()),
                },
            ),
        ],
        checks: vec![Check {
            service: "rgs-n-freshness-check.service".into(),
            timer: "f.timer".into(),
        }],
        pairing: vec![],
        wireguard: None,
    });
    let asked: Vec<String> = std::fs::read_to_string(&log)
        .unwrap()
        .lines()
        .map(|l| l.split(" --property").next().unwrap().to_owned())
        .collect();
    std::fs::remove_file(&log).unwrap();
    std::fs::remove_file(&tool).unwrap();
    assert_eq!(
        asked,
        [
            "show stopped.service",
            "show rgs.service",
            "show f.timer",
            "--json=short get-property org.freedesktop.systemd1 /org/freedesktop/systemd1/unit/f_2etimer org.freedesktop.systemd1.Timer LastTriggerUSecMonotonic",
            "show rgs-n-freshness-check.service",
        ]
    );
    assert_eq!(report.checks[0].verdict, crate::verdict::CheckVerdict::Ok);
    assert_eq!(report.checks[0].last_trigger_monotonic, Some(5));
    assert_eq!(report.services[0].kind, "bitcoind");
    assert_eq!(report.services[0].networks, [("n".into(), Vec::new())]);
    let rgs = &report.services[1].networks[0].1;
    assert_eq!(rgs[0].0, "error");
    assert_eq!(rgs[1], ("freshness_result".into(), string("success")));
}

fn copy_exec(name: &str, script: &str) -> std::path::PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let source = temp_file(&format!("{name}.sh"), script);
    let path = source.with_extension("");
    let copied = Command::new("cp").arg(&source).arg(&path).status().unwrap();
    assert!(copied.success());
    std::fs::remove_file(source).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    path
}

#[test]
fn wireguard_route_overlaps_reports_exit_and_malformed_json() {
    let check_for = |ip| WireguardCheck {
        ip,
        tunnels: vec![crate::manifest::WireguardTunnel {
            unit: "tender-stack-relay-wg.service".into(),
            interface: "wg-relay".into(),
            addresses: vec![crate::manifest::TunnelAddress {
                label: "tunnel address".into(),
                address: std::net::Ipv4Addr::new(10, 100, 0, 1),
                options: "services.tender-stack.relay.tunnel.address".into(),
            }],
        }],
    };

    let failing_ip = copy_exec("ip-fail", "#!/bin/sh\necho 'netlink denied' >&2\nexit 2\n");
    let expected_fail_tool = tool_name(&failing_ip);
    let err = wireguard_route_overlaps(&check_for(failing_ip.clone())).unwrap_err();
    std::fs::remove_file(&failing_ip).unwrap();
    assert_eq!(
        err,
        ProbeError::Exit {
            tool: expected_fail_tool,
            code: 2,
            stderr: "netlink denied".into(),
        }
    );

    let bad_json_ip = copy_exec("ip-bad-json", "#!/bin/sh\necho 'not-json'\n");
    let expected_bad_tool = tool_name(&bad_json_ip);
    let err = wireguard_route_overlaps(&check_for(bad_json_ip.clone())).unwrap_err();
    std::fs::remove_file(&bad_json_ip).unwrap();
    assert!(
        matches!(err, ProbeError::NotJson { ref tool, .. } if tool == &expected_bad_tool),
        "{err:?}"
    );
}
