//! Spec: specs/deployment-and-bootstrap.md: the built `tender-stack` against stand-ins for the host's commands.

use std::fs;
use std::os::unix::fs::symlink;
use std::path::PathBuf;
use std::process::{Command, Stdio};

use tender_stack_core::json::JsonValue;

struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

impl Scratch {
    fn new(name: &str) -> Self {
        let dir =
            std::env::temp_dir().join(format!("tender-stack-cli-{name}-{}", std::process::id()));
        fs::create_dir(&dir).expect("a new directory");
        Self(dir)
    }

    fn put(&self, name: &str, text: &str) {
        fs::write(self.0.join(name), text).expect("write");
    }

    /// Links the stand-in for a command, which prints `<name>.out`.
    fn tool(&self, name: &str) -> String {
        let tool = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake-tool");
        let path = self.0.join(name);
        symlink(tool, &path).expect("symlink");
        path.display().to_string()
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_tender-stack"));
        command
            .args(args)
            .current_dir(&self.0)
            .env("FAKE_DIR", &self.0)
            .env_remove("TENDER_STACK_BOOTSTRAP_MANIFEST")
            .env_remove("TENDER_STACK_STATUS_MANIFEST")
            .stdin(Stdio::null());
        command
    }

    fn run(&self, args: &[&str]) -> (Option<i32>, String, String) {
        output(&mut self.command(args))
    }
}

fn output(command: &mut Command) -> (Option<i32>, String, String) {
    let out = command.output().expect("tender-stack runs");
    let text = |b| String::from_utf8(b).expect("UTF-8");
    (out.status.code(), text(out.stdout), text(out.stderr))
}

fn parsed(text: &str) -> JsonValue {
    JsonValue::parse(text).expect(text)
}

fn str_at<'a>(value: &'a JsonValue, path: &[&str]) -> &'a str {
    path.iter()
        .try_fold(value, |v, key| v.get(key))
        .and_then(JsonValue::as_str)
        .unwrap_or_else(|| panic!("{path:?} in {value:?}"))
}

fn first_error(report: &JsonValue) -> &JsonValue {
    &report
        .get("errors")
        .and_then(JsonValue::as_array)
        .expect("errors")[0]
}

#[test]
fn help_points_agents_at_the_skill() {
    let dir = Scratch::new("help");
    let (code, stdout, stderr) = dir.run(&["--help"]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert!(
        stdout.contains("AI agents: run `tender-stack skill` first"),
        "{stdout}"
    );

    let (code, stdout, _) = dir.run(&["init", "--help"]);
    assert_eq!(code, Some(0));
    assert!(
        stdout.starts_with("Usage: tender-stack init <dir>"),
        "{stdout}"
    );
    assert!(
        stdout.contains("run tender-stack skill first") && !stdout.contains("tender-stack-init"),
        "{stdout}"
    );

    assert_eq!(dir.run(&["help", "init"]).0, Some(2));

    for command in ["bootstrap", "status", "utxo-pool"] {
        let (code, stdout, _) = dir.run(&[command, "--help"]);
        assert_eq!(code, Some(0));
        assert!(stdout.contains("--manifest <PATH>"), "{stdout}");
    }
    let (code, stdout, _) = dir.run(&["--help"]);
    assert_eq!(code, Some(0));
    assert!(
        stdout.contains("broadcasts and spends fees unless --inspect or --dry-run"),
        "{stdout}"
    );
    let (code, stdout, _) = dir.run(&["status", "--help"]);
    assert_eq!(code, Some(0));
    assert!(stdout.contains("--check"), "{stdout}");
    assert!(stdout.contains("--ready"), "{stdout}");
    assert!(stdout.contains("Run as root for --ready"), "{stdout}");
    let (code, stdout, _) = dir.run(&["utxo-pool", "--help"]);
    assert_eq!(code, Some(0));
    assert!(stdout.contains("--inspect"), "{stdout}");
    assert!(stdout.contains("--dry-run"), "{stdout}");
    assert!(stdout.contains("--macaroon-file"), "{stdout}");
}

#[test]
fn version_and_skill_are_printed() {
    let dir = Scratch::new("skill");
    assert_eq!(
        dir.run(&["--version"]),
        (Some(0), "tender-stack 0.1.0\n".into(), String::new())
    );
    let skill = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../skills/deploy-tender-stack/SKILL.md"
    );
    let (code, stdout, stderr) = dir.run(&["skill"]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    // The package's source holds tools/ alone.
    match fs::read_to_string(skill) {
        Ok(expected) => assert_eq!(stdout, expected),
        Err(e) => assert_eq!(e.kind(), std::io::ErrorKind::NotFound, "{skill}: {e}"),
    }
    assert_eq!(dir.run(&["init", "--skill"]), (code, stdout, stderr));
}

const PRIVATE: [&str; 6] = [
    "init",
    "--non-interactive",
    "--profile",
    "private-node",
    "--network",
    "regtest",
];

#[test]
fn init_writes_a_file_reports_json_and_scaffolds() {
    let dir = Scratch::new("init");
    let mut args = PRIVATE.to_vec();
    args.push("--toml-only");
    assert_eq!(
        dir.run(&args).0,
        Some(0),
        "the file is written to tender-stack.toml"
    );
    let written = fs::read_to_string(dir.0.join("tender-stack.toml")).expect("tender-stack.toml");
    assert!(
        written.contains("profile = \"private-node\"\n"),
        "{written}"
    );

    args.extend(["--json", "--force"]);
    let (code, stdout, stderr) = dir.run(&args);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert_eq!(str_at(&parsed(&stdout), &["mode"]), "toml-only");

    let mut args = PRIVATE.to_vec();
    args.insert(1, "repo");
    let (code, _, stderr) = dir.run(&args);
    assert_eq!(code, Some(0), "{stderr}");
    assert!(dir.0.join("repo/flake.nix").exists());
    assert!(dir.0.join("repo/.git/index").exists());
}

fn status_host(name: &str, state: &str) -> (Scratch, String) {
    let dir = Scratch::new(name);
    let manifest = format!(
        r#"{{"tools": {{"systemctl": "{}", "busctl": "{}"}},
            "daemons": [{{"unit": "a.service"}}], "checks": [], "pairing": []}}"#,
        dir.tool("systemctl"),
        dir.tool("busctl"),
    );
    dir.put("status.json", &manifest);
    dir.put(
        "systemctl.out",
        &format!("LoadState=loaded\nActiveState={state}\n"),
    );
    let path = dir.0.join("status.json").display().to_string();
    (dir, path)
}

#[test]
fn status_reports_and_checks() {
    let (dir, manifest) = status_host("status", "failed");
    let (code, stdout, stderr) = dir.run(&["status", "--manifest", &manifest]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert_eq!(
        stdout,
        "UNIT       STATE   HEALTH\na.service  failed  not_active\n"
    );

    let (code, stdout, _) = output(
        dir.command(&["status", "--json", "--check"])
            .env("TENDER_STACK_STATUS_MANIFEST", &manifest),
    );
    assert_eq!(code, Some(1));
    assert_eq!(
        parsed(&stdout).get("healthy"),
        Some(&JsonValue::Bool(false))
    );

    dir.put("systemctl.out", "LoadState=loaded\nActiveState=active\n");
    assert_eq!(
        dir.run(&["status", "--check", "--manifest", &manifest]).0,
        Some(0)
    );
}

#[test]
fn status_ready_distinguishes_unit_health_from_sync_readiness() {
    let dir = Scratch::new("status-ready");
    let systemctl = dir.tool("systemctl");
    let busctl = dir.tool("busctl");
    let bitcoin_cli = dir.tool("bitcoin-cli");
    dir.put("systemctl.out", "LoadState=loaded\nActiveState=active\n");
    dir.put(
        "bitcoin-cli.out",
        r#"{"chain":"regtest","blocks":0,"headers":0,"initialblockdownload":true}"#,
    );
    let manifest = dir.0.join("status.json");
    dir.put(
        "status.json",
        &format!(
            r#"{{
              "tools": {{"systemctl": "{systemctl}", "busctl": "{busctl}"}},
              "daemons": [
                {{"unit": "bitcoind-regtest.service", "kind": "bitcoind", "network": "regtest", "cli": "{bitcoin_cli}"}}
              ],
              "checks": [],
              "pairing": []
            }}"#
        ),
    );
    let path = manifest.display().to_string();

    let (code, stdout, stderr) = dir.run(&["status", "--check", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""), "{stdout}");
    assert!(!stdout.contains("readiness:"), "{stdout}");

    let (code, stdout, stderr) = dir.run(&["status", "--ready", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(1), ""), "{stdout}");
    assert!(stdout.contains("readiness: not ready\n"), "{stdout}");
    assert!(
        stdout.contains("  - bitcoind regtest: initial block download in progress (blocks 0/0)"),
        "{stdout}"
    );

    let (code, stdout, stderr) = dir.run(&["status", "--ready", "--json", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(1), ""), "{stdout}");
    let report = parsed(&stdout);
    assert_eq!(report.get("healthy"), Some(&JsonValue::Bool(true)));
    assert_eq!(report.get("ready"), Some(&JsonValue::Bool(false)));
    let reasons = report
        .get("not_ready")
        .and_then(JsonValue::as_array)
        .expect("not_ready array");
    assert_eq!(reasons.len(), 1);
    assert_eq!(str_at(&reasons[0], &["subject"]), "bitcoind regtest");
    assert_eq!(str_at(&reasons[0], &["code"]), "bitcoind_ibd");

    dir.put(
        "bitcoin-cli.out",
        r#"{"chain":"regtest","blocks":1,"headers":1,"initialblockdownload":false}"#,
    );
    let (code, stdout, stderr) = dir.run(&["status", "--ready", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""), "{stdout}");
    assert!(stdout.ends_with("\nreadiness: ready\n"), "{stdout}");

    let (code, stdout, stderr) = dir.run(&["status", "--ready", "--json", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""), "{stdout}");
    let report = parsed(&stdout);
    assert_eq!(report.get("healthy"), Some(&JsonValue::Bool(true)));
    assert_eq!(report.get("ready"), Some(&JsonValue::Bool(true)));
    assert_eq!(report.get("not_ready"), Some(&JsonValue::Array(vec![])));

    for other in ["--check", "--prometheus", "--pairing"] {
        let (code, stdout, stderr) = dir.run(&["status", "--ready", other]);
        assert_eq!((code, stdout.as_str()), (Some(2), ""), "{other} {stderr}");
        assert!(stderr.contains("conflicts with"), "{other}: {stderr}");
    }
}

/// The metrics without the sample that changes from run to run.
fn untimed(metrics: &str) -> String {
    metrics
        .split_inclusive('\n')
        .filter(|line| !line.starts_with("tender_stack_status_scrape_timestamp_seconds "))
        .collect()
}

fn helper_metrics(healthy: u8) -> String {
    format!(
        "# HELP tender_stack_healthy 1 when every unit and check is healthy.\n\
         # TYPE tender_stack_healthy gauge\n\
         tender_stack_healthy {healthy}\n\
         # HELP tender_stack_status_scrape_timestamp_seconds Unix time the report was collected.\n\
         # TYPE tender_stack_status_scrape_timestamp_seconds gauge\n\
         # HELP tender_stack_unit_healthy 1 when the unit is healthy.\n\
         # TYPE tender_stack_unit_healthy gauge\n\
         tender_stack_unit_healthy{{unit=\"a.service\",kind=\"helper\",network=\"\"}} {healthy}\n"
    )
}

#[test]
fn status_prints_metrics() {
    let (dir, manifest) = status_host("metrics", "failed");
    let args = ["status", "--prometheus", "--manifest", &manifest];
    let (code, stdout, stderr) = dir.run(&args);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert_eq!(untimed(&stdout), helper_metrics(0));
    let collected: u64 = stdout
        .lines()
        .find_map(|l| l.strip_prefix("tender_stack_status_scrape_timestamp_seconds "))
        .and_then(|v| v.parse().ok())
        .expect("a timestamp");
    assert!(collected > 0);

    let (code, stdout, stderr) = dir.run(&[&args[..], &["--check"]].concat());
    assert_eq!((code, stderr.as_str()), (Some(1), ""));
    assert_eq!(untimed(&stdout), helper_metrics(0));

    dir.put("systemctl.out", "LoadState=loaded\nActiveState=active\n");
    let (code, stdout, _) = dir.run(&[&args[..], &["--check"]].concat());
    assert_eq!(code, Some(0));
    assert_eq!(untimed(&stdout), helper_metrics(1));

    let (code, stdout, stderr) = dir.run(&["status", "--json", "--prometheus"]);
    assert_eq!((code, stderr.as_str()), (Some(2), ""));
    assert_eq!(
        str_at(first_error(&parsed(&stdout)), &["code"]),
        "conflicting_flags"
    );

    let (code, stdout, stderr) = dir.run(&["status", "--prometheus=hunter2"]);
    assert_eq!(
        (code, stdout.as_str(), stderr.as_str()),
        (
            Some(2),
            "",
            "tender-stack: --prometheus takes no value. See `tender-stack --help`\n"
        )
    );
}

#[test]
fn status_prints_pairing() {
    let dir = Scratch::new("pairing");
    let systemctl = dir.tool("systemctl");
    let busctl = dir.tool("busctl");
    let ldk_cli = dir.tool("ldk-cli");
    let node_id = "02".to_owned() + &"11".repeat(32);
    dir.put("systemctl.out", "LoadState=loaded\nActiveState=active\n");
    dir.put(
        "ldk-cli.out",
        &format!(r#"{{"node_id":"{node_id}","current_best_block":{{"height":42}}}}"#),
    );
    let manifest = dir.0.join("status.json");
    dir.put(
        "status.json",
        &format!(
            r#"{{
              "tools": {{"systemctl": "{systemctl}", "busctl": "{busctl}"}},
              "daemons": [
                {{"unit": "ldk-server-mutinynet.service", "kind": "ldk-server", "network": "mutinynet", "cli": "{ldk_cli}"}}
              ],
              "checks": [],
              "pairing": [
                {{
                  "network": "mutinynet",
                  "esplora": "https://esplora.example.test",
                  "vss": "https://vss.example.test/vss",
                  "rgs": "https://rgs.example.test/snapshot/v2",
                  "rgs_pruned": "https://rgs.example.test/snapshot/v2/pruned",
                  "lsp_address": "203.0.113.10:39735"
                }}
              ]
            }}"#
        ),
    );
    let path = manifest.display().to_string();

    let (code, stdout, stderr) = dir.run(&["status", "--pairing", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert_eq!(
        stdout,
        format!(
            "# mutinynet\n\
             ESPLORA_URL=https://esplora.example.test\n\
             VSS_URL=https://vss.example.test/vss\n\
             RGS_URL=https://rgs.example.test/snapshot/v2\n\
             RGS_PRUNED_URL=https://rgs.example.test/snapshot/v2/pruned\n\
             LSP_NODE_ID={node_id}\n\
             LSP_ADDRESS=203.0.113.10:39735\n\
             LSP_PEER={node_id}@203.0.113.10:39735\n\
             # Note: RGS_PRUNED_URL is the bounded stream for memory-limited clients; switching a client with a persisted network graph between RGS_URL and RGS_PRUNED_URL requires resetting its saved graph to 0.\n"
        )
    );

    let (code, stdout, stderr) = dir.run(&["status", "--pairing", "--json", "--manifest", &path]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    let report = parsed(&stdout);
    assert_eq!(report.get("healthy"), Some(&JsonValue::Bool(true)));
    let entries = report
        .get("pairing")
        .and_then(JsonValue::as_array)
        .expect("pairing array");
    assert_eq!(entries.len(), 1);
    assert_eq!(
        str_at(&entries[0], &["rgs_pruned"]),
        "https://rgs.example.test/snapshot/v2/pruned"
    );
    assert_eq!(
        str_at(&entries[0], &["lsp_peer"]),
        format!("{node_id}@203.0.113.10:39735")
    );
    assert_eq!(
        entries[0].get("lsps2_token_required"),
        Some(&JsonValue::Bool(false))
    );

    dir.put(
        "status-token.json",
        &format!(
            r#"{{
              "tools": {{"systemctl": "{systemctl}", "busctl": "{busctl}"}},
              "daemons": [
                {{"unit": "ldk-server-mutinynet.service", "kind": "ldk-server", "network": "mutinynet", "cli": "{ldk_cli}"}}
              ],
              "checks": [],
              "pairing": [
                {{
                  "network": "mutinynet",
                  "esplora": "https://esplora.example.test",
                  "vss": "https://vss.example.test/vss",
                  "rgs": null,
                  "lsp_address": "203.0.113.10:39735",
                  "lsps2_token_required": true
                }}
              ]
            }}"#
        ),
    );
    let token_manifest = dir.0.join("status-token.json").display().to_string();
    let (code, stdout, stderr) = dir.run(&["status", "--pairing", "--manifest", &token_manifest]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert!(
        stdout.contains("# Note: LSPS2 token authentication is enabled"),
        "{stdout}"
    );
    assert!(!stdout.contains("RGS_PRUNED_URL="), "{stdout}");
    assert!(!stdout.contains("# Note: RGS_PRUNED_URL"), "{stdout}");
    let (code, stdout, stderr) = dir.run(&[
        "status",
        "--pairing",
        "--json",
        "--manifest",
        &token_manifest,
    ]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    let report = parsed(&stdout);
    let entries = report
        .get("pairing")
        .and_then(JsonValue::as_array)
        .expect("pairing array");
    assert_eq!(entries[0].get("rgs_pruned"), Some(&JsonValue::Null));
    assert_eq!(
        entries[0].get("lsps2_token_required"),
        Some(&JsonValue::Bool(true))
    );

    let (code, stdout, stderr) = dir.run(&["status", "--pairing", "--prometheus"]);
    assert_eq!((code, stdout.as_str()), (Some(2), ""));
    assert!(stderr.contains("conflicts with"), "{stderr}");
}

#[test]
fn a_missing_status_manifest_names_the_option() {
    let dir = Scratch::new("no-status");
    // Not the default path, which the machine running the tests may have.
    let (code, stdout, stderr) = dir.run(&["status", "--manifest", "absent.json"]);
    assert_eq!((code, stdout.as_str()), (Some(1), ""));
    assert!(
        stderr.starts_with("tender-stack status: cannot read the manifest absent.json: ")
            && stderr.ends_with(": set services.tender-stack.status.enable = true on this host\n"),
        "{stderr}"
    );

    let (code, stdout, stderr) = dir.run(&["status", "--json", "--manifest", "absent.json"]);
    assert_eq!((code, stderr.as_str()), (Some(1), ""));
    let report = parsed(&stdout);
    assert_eq!(str_at(&report, &["error_kind"]), "manifest");
    assert!(
        str_at(first_error(&report), &["message"]).contains("services.tender-stack.status.enable")
    );

    if !PathBuf::from("/etc/tender-stack/status.json").exists() {
        let (code, _, stderr) = dir.run(&["status"]);
        assert_eq!(code, Some(1));
        assert!(
            stderr.contains("/etc/tender-stack/status.json: "),
            "{stderr}"
        );
    }
}

#[test]
fn bootstrap_runs_one_pass_from_its_manifest() {
    let dir = Scratch::new("bootstrap");
    let manifest = format!(
        r#"{{"anchor_reserve_per_channel_sats": 25000, "profile": "full-lsp",
        "network": "regtest", "alias": "node", "state_dir": "{state}",
        "lsps2": {{"advertise_service": false, "opening_fee_ppm": 10000,
            "min_opening_fee_msat": 0, "min_payment_size_msat": 1010102,
            "max_payment_size_msat": 250000000, "over_provisioning_ppm": 1000000}},
        "peers": [],
        "tools": {{"tender_stack": "{status}", "bitcoin_cli": "{bitcoin}",
            "ldk_server_cli": "{cli}", "ldk_server_export_seed": "/bin/export-seed"}}}}"#,
        state = dir.0.join("state").display(),
        status = dir.tool("tender-stack"),
        bitcoin = dir.tool("bitcoin-cli"),
        cli = dir.tool("cli"),
    );
    dir.put("manifest.json", &manifest);
    dir.put(
        "tender-stack.out",
        r#"{"healthy": true, "checks": [], "services": {},
            "units": [{"unit": "ldk-server-regtest.service", "healthy": true}]}"#,
    );
    dir.put(
        "bitcoin-cli.out",
        r#"{"blocks": 10, "headers": 10, "initialblockdownload": false}"#,
    );
    dir.put(
        "get-node-info.out",
        r#"{"node_id": "03ff", "current_best_block": {"height": 10}}"#,
    );
    let (code, stdout, stderr) = dir.run(&[
        "bootstrap",
        "--once",
        "--json",
        "--manifest",
        "manifest.json",
    ]);
    assert_eq!((code, stderr.as_str()), (Some(10), ""), "{stdout}");
    assert_eq!(
        str_at(&parsed(&stdout), &["pause", "reason"]),
        "seed_backup_required"
    );
}

#[test]
fn a_refused_command_line_names_the_flag() {
    let dir = Scratch::new("refused");
    assert_eq!(
        dir.run(&["status", "--bogus"]),
        (
            Some(2),
            String::new(),
            "tender-stack: unknown argument --bogus. See `tender-stack --help`\n".into()
        )
    );
    assert_eq!(
        dir.run(&["status", "--json", "--json"]),
        (
            Some(2),
            concat!(
                r#"{"ok":false,"error_kind":"usage","errors":[{"code":"repeated_flag","#,
                r#""field":"--json","message":"--json is given twice"}]}"#,
                "\n"
            )
            .into(),
            String::new()
        )
    );
    for (args, code) in [
        (&["--once", "--watch"][..], "conflicting_flags"),
        (&["--interval", "5"], "missing_flag"),
        (&["--watch", "--interval", "0"], "bad_value"),
        (&["--retry-peer"], "bad_value"),
        (&["--watch", "--interval", "3601"], "bad_value"),
        (&["--fee-buffer-sats", "0"], "bad_value"),
        (&["--fee-buffer-sats", "10000001"], "bad_value"),
        (&["--json"], "repeated_flag"),
        (&["--once=yes"], "unexpected_value"),
    ] {
        let mut all = vec!["bootstrap", "--json"];
        all.extend(args);
        let (status, stdout, stderr) = dir.run(&all);
        assert_eq!(
            (status, stderr.as_str()),
            (Some(2), ""),
            "{args:?} {stdout}"
        );
        let report = parsed(&stdout);
        assert_eq!(str_at(&report, &["status"]), "error");
        assert_eq!(str_at(first_error(&report), &["code"]), code, "{args:?}");
    }
    let (code, stdout, stderr) = dir.run(&[]);
    assert_eq!((code, stdout.as_str()), (Some(2), ""));
    assert_eq!(
        stderr,
        "tender-stack: name a subcommand: init, bootstrap, status, utxo-pool or skill. See `tender-stack --help`\n"
    );
}

#[test]
fn utxo_pool_inspects_dry_runs_splits_and_writes_status_file() {
    let dir = Scratch::new("utxo-pool");
    let cli = dir.tool("ldk-server-cli");
    let status_file = dir.0.join("last-run.json");
    let status_path = status_file.display().to_string();
    let manifest = dir.0.join("status.json");
    dir.put(
        "status.json",
        &format!(
            r#"{{
              "tools": {{"systemctl": "/bin/true", "busctl": "/bin/true"}},
              "daemons": [
                {{"unit": "ldk-server-regtest.service", "kind": "ldk-server", "network": "regtest", "cli": "{cli}"}}
              ],
              "checks": [],
              "pairing": []
            }}"#
        ),
    );
    let manifest_path = manifest.display().to_string();

    dir.put(
        "ldk-server-cli.out",
        r#"{"confirmed_unlocked_sats":1000000,"confirmed_unlocked_count":2,"confirmed_unlocked_largest_sats":700000,"unconfirmed_change_sats":0,"total_anchor_channels_reserve_sats":25000,"active_lsps2_buy_reservations_count":0,"active_lsps2_buy_reservations_sats":0,"onchain_payment_fee_rate_sat_per_kwu":253,"rolling_24h_split_fees_sats":0}"#,
    );
    let (code, stdout, stderr) = dir.run(&["utxo-pool", "--inspect", "--manifest", &manifest_path]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert!(
        stdout.contains("Confirmed unlocked: 2 coins, 1000000 sat (largest: 700000 sat)"),
        "{stdout}"
    );

    dir.put(
        "ldk-server-cli.out",
        r#"{"txid":null,"dry_run":true,"skipped":false,"outputs_created":6,"eligible_outputs_created":5,"inputs_consumed":1,"fee_sats":800,"fee_rate_sat_per_kwu":253,"confirmed_utxos_before":2,"used_last_coin_opt_in":false}"#,
    );
    let (code, stdout, stderr) = dir.run(&[
        "utxo-pool",
        "--dry-run",
        "--cli-bin",
        &cli,
        "--base-url",
        "127.0.0.1:13536",
        "--status-file",
        &status_path,
    ]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    assert!(
        stdout.contains("DRY RUN (no transaction signed or broadcast)"),
        "{stdout}"
    );
    let recorded = parsed(&fs::read_to_string(&status_file).expect("status file"));
    assert_eq!(str_at(&recorded, &["outcome"]), "dry_run");
    assert_eq!(recorded.get("blocked"), Some(&JsonValue::Bool(false)));

    dir.put(
        "ldk-server-cli.out",
        r#"{"txid":null,"dry_run":false,"skipped":true,"skip_reason":"FeeRateExceedsCap","detail":"feerate above cap","outputs_created":0,"eligible_outputs_created":0,"inputs_consumed":0,"fee_sats":0,"fee_rate_sat_per_kwu":0,"confirmed_utxos_before":2,"used_last_coin_opt_in":false}"#,
    );
    let (code, stdout, stderr) = dir.run(&[
        "utxo-pool",
        "--json",
        "--cli-bin",
        &cli,
        "--status-file",
        &status_path,
    ]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    let report = parsed(&stdout);
    assert_eq!(str_at(&report, &["outcome"]), "skipped");
    assert_eq!(str_at(&report, &["skip_reason"]), "FeeRateExceedsCap");
    assert_eq!(report.get("blocked"), Some(&JsonValue::Bool(true)));

    let (code, stdout, stderr) = dir.run(&[
        "utxo-pool",
        "--json",
        "--cli-bin",
        &cli,
        "--base-url",
        "https://127.0.0.1:13536",
    ]);
    assert_eq!((code, stderr.as_str()), (Some(1), ""));
    assert_eq!(str_at(&parsed(&stdout), &["error_kind"]), "config");

    let victim = dir.0.join("victim");
    fs::write(&victim, "untouched").expect("victim");
    let bad_status = dir.0.join("symlink-status.json");
    symlink(&victim, &bad_status).expect("symlink");
    let bad_status_path = bad_status.display().to_string();
    dir.put(
        "ldk-server-cli.out",
        r#"{"txid":"cafebabe0123","dry_run":false,"skipped":false,"outputs_created":6,"eligible_outputs_created":5,"inputs_consumed":1,"fee_sats":900,"fee_rate_sat_per_kwu":253,"confirmed_utxos_before":2,"used_last_coin_opt_in":false}"#,
    );
    let (code, stdout, stderr) = dir.run(&[
        "utxo-pool",
        "--cli-bin",
        &cli,
        "--status-file",
        &bad_status_path,
    ]);
    assert_eq!((code, stdout.as_str()), (Some(1), ""));
    assert!(stderr.contains("it is a symlink"), "{stderr}");

    let mid_status = dir.0.join("midflight-status.json");
    let mid_status_path = mid_status.display().to_string();
    let mid_cli = dir.0.join("midflight-cli");
    fs::write(
        &mid_cli,
        format!(
            "#!/bin/sh\nln -sf {} {}\nprintf '%s\\n' '{{\"txid\":\"cafebabe0123\",\"dry_run\":false,\"skipped\":false,\"outputs_created\":6,\"eligible_outputs_created\":5,\"inputs_consumed\":1,\"fee_sats\":900,\"fee_rate_sat_per_kwu\":253,\"confirmed_utxos_before\":2,\"used_last_coin_opt_in\":false}}'\n",
            victim.display(),
            mid_status.display()
        ),
    )
    .expect("midflight-cli");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        fs::set_permissions(&mid_cli, fs::Permissions::from_mode(0o755)).expect("chmod");
    }
    let mid_cli_path = mid_cli.display().to_string();

    let (code, stdout, stderr) = dir.run(&[
        "utxo-pool",
        "--cli-bin",
        &mid_cli_path,
        "--status-file",
        &mid_status_path,
    ]);
    assert_eq!(code, Some(1));
    assert!(
        stdout.contains("BROADCAST: self-split transaction cafebabe0123"),
        "{stdout}"
    );
    assert!(stderr.contains("it is a symlink"), "{stderr}");
    fs::remove_file(&mid_status).expect("rm mid_status");

    let (code, stdout, stderr) = dir.run(&[
        "utxo-pool",
        "--json",
        "--cli-bin",
        &mid_cli_path,
        "--status-file",
        &mid_status_path,
    ]);
    assert_eq!((code, stderr.as_str()), (Some(1), ""));
    let report = parsed(&stdout);
    assert_eq!(report.get("ok"), Some(&JsonValue::Bool(false)));
    assert_eq!(str_at(&report, &["error_kind"]), "status_file");
    assert_eq!(
        report.get("may_have_broadcast"),
        Some(&JsonValue::Bool(true))
    );
    assert_eq!(str_at(&report, &["outcome", "txid"]), "cafebabe0123");
    assert_eq!(fs::read_to_string(&victim).expect("victim"), "untouched");
}

#[test]
fn no_refusal_repeats_a_value() {
    let dir = Scratch::new("secret");
    // No `--json` here: each line runs without it and with it appended.
    let lines: [&[&str]; 32] = [
        &["init", "--bogus=hunter2"],
        &["init", "--non-interactive", "repo", "hunter2"],
        &["init", "--", "--hunter2"],
        &["bootstrap", "--interval=hunter2"],
        &["bootstrap", "--watch", "--interval=hunter2"],
        &["bootstrap", "--fee-buffer-sats", "hunter2"],
        &["bootstrap", "--once=hunter2"],
        &["bootstrap", "--once", "--watch"],
        &["bootstrap", "hunter2"],
        &["bootstrap", "-x=hunter2"],
        &["bootstrap", "--manifest=hunter2", "--manifest=hunter2"],
        &["bootstrap", "--", "--hunter2"],
        &["status", "--bogus"],
        &["status", "--bogus=hunter2"],
        &["status", "--json=hunter2"],
        &["status", "--prometheus=hunter2"],
        &["status", "--ready=hunter2"],
        &["status", "hunter2"],
        &["status", "--", "--hunter2"],
        &["utxo-pool", "--bogus=hunter2"],
        &["utxo-pool", "--max-fee-rate-sat-per-vb=hunter2"],
        &["utxo-pool", "--max-outputs=hunter2"],
        &["utxo-pool", "--dry-run=hunter2"],
        &["utxo-pool", "--macaroon-file=hunter2", "--manifest=hunter2"],
        &["utxo-pool", "hunter2"],
        &["utxo-pool", "--", "--hunter2"],
        &["skill", "hunter2"],
        &["skill", "--", "--hunter2"],
        &["--bogus=hunter2"],
        &["--bogus", "hunter2"],
        &["--", "--hunter2"],
        &["hunter2"],
    ];
    for line in lines {
        refused_quietly(&dir, line);
    }
    // What follows `--` is not a flag, however it is spelled.
    let report = refused_quietly(&dir, &["status", "--", "--hunter2"]);
    assert_eq!(first_error(&report).get("field"), Some(&JsonValue::Null));
    assert_eq!(
        str_at(first_error(&report), &["message"]),
        "unexpected argument"
    );
    let report = refused_quietly(&dir, &["init", "--", "--hunter2"]);
    assert_eq!(str_at(first_error(&report), &["field"]), "--");
    // Values tender-stack-init's own parser quotes, each on a line that gets as far as reading it.
    for (flag, value, code) in [
        ("--network", "hunter2", "invalid_value"),
        ("--peer", "hunter2", "invalid_peer"),
        ("--peer", "a@b:1,1,hunter2=1", "invalid_peer"),
        ("--bitcoind-db-cache", "hunter2", "invalid_value"),
    ] {
        let mut line = vec![
            "init",
            "--non-interactive",
            "--toml-only",
            "--profile",
            "private-node",
        ];
        if flag != "--network" {
            line.extend(["--network", "regtest"]);
        }
        line.extend([flag, value]);
        let report = refused_quietly(&dir, &line);
        assert_eq!(str_at(first_error(&report), &["code"]), code, "{line:?}");
    }
    assert!(!dir.0.join("tender-stack.toml").exists());
}

/// Runs `line` for a person and with `--json`, and returns the JSON report.
fn refused_quietly(dir: &Scratch, line: &[&str]) -> JsonValue {
    let run = |args: &[&str]| {
        let (code, stdout, stderr) = dir.run(args);
        assert_eq!(code, Some(2), "{args:?}: {stdout}{stderr}");
        assert!(
            !stdout.contains("hunter2") && !stderr.contains("hunter2"),
            "{args:?}: {stdout}{stderr}"
        );
        (stdout, stderr)
    };
    run(line);
    let mut args = line.to_vec();
    args.push("--json");
    let (stdout, stderr) = run(&args);
    assert_eq!(stderr, "", "{args:?}");
    parsed(&stdout)
}
