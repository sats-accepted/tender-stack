//! Spec: specs/deployment-and-bootstrap.md: the built `tender-stack bootstrap` against stand-ins for the host's commands.

use std::fs::{self, File};
use std::io::{BufRead as _, BufReader, Read as _};
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};

use tender_stack_core::json::JsonValue;

struct Host(PathBuf);

impl Drop for Host {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

const PEER: &str = "02aa";

impl Host {
    /// A synced `full-lsp` host with one declared peer and an empty wallet.
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "tender-stack-cli-bootstrap-{name}-{}",
            std::process::id()
        ));
        fs::create_dir(&dir).expect("a new directory");
        let host = Self(dir);
        let tool = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake-tool");
        // Links, because a script written here could still be open for writing when it is run.
        for command in ["tender-stack", "bitcoin-cli", "cli"] {
            symlink(tool, host.0.join(command)).expect("symlink");
        }
        let path = |name: &str| host.0.join(name).display().to_string();
        let manifest = format!(
            r#"{{"anchor_reserve_per_channel_sats": 25000, "profile": "full-lsp",
            "network": "regtest", "alias": "node", "state_dir": "{state}",
            "lsps2": {{"advertise_service": false, "opening_fee_ppm": 10000,
                "min_opening_fee_msat": 0, "min_payment_size_msat": 1010102,
                "max_payment_size_msat": 250000000, "over_provisioning_ppm": 1000000}},
            "peers": [{{"uri": "{PEER}@127.0.0.1:9735", "capacity_sats": 100000,
                "announce": true, "min_channel_sats": null}}],
            "tools": {{"tender_stack": "{status}", "bitcoin_cli": "{bitcoin}",
                "ldk_server_cli": "{cli}", "ldk_server_export_seed": "/bin/export-seed"}}}}"#,
            state = path("state"),
            status = path("tender-stack"),
            bitcoin = path("bitcoin-cli"),
            cli = path("cli"),
        );
        host.put("manifest.json", &manifest);
        host.put(
            "tender-stack.out",
            r#"{"healthy": true, "checks": [], "services": {},
                "units": [{"unit": "ldk-server-regtest.service", "healthy": true}]}"#,
        );
        host.put(
            "bitcoin-cli.out",
            r#"{"blocks": 10, "headers": 10, "initialblockdownload": false}"#,
        );
        host.put(
            "get-node-info.out",
            r#"{"node_id": "03ff", "current_best_block": {"height": 10}}"#,
        );
        host.put("list-channels.out", r#"{"channels": []}"#);
        host.balance(0);
        host.put("onchain-receive.out", r#"{"address": "bcrt1qdeposit"}"#);
        host
    }

    fn put(&self, name: &str, text: &str) {
        fs::write(self.0.join(name), text).expect("write");
    }

    fn balance(&self, sats: u64) {
        self.put(
            "get-balances.out",
            &format!(
                r#"{{"total_onchain_balance_sats": {sats}, "spendable_onchain_balance_sats": {sats},
                "total_anchor_channels_reserve_sats": 0, "total_lightning_balance_sats": 0}}"#
            ),
        );
    }

    fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_tender-stack"));
        command
            .arg("bootstrap")
            .args(args)
            .env("FAKE_DIR", &self.0)
            .env(
                "TENDER_STACK_BOOTSTRAP_MANIFEST",
                self.0.join("manifest.json"),
            )
            .stdin(Stdio::null());
        command
    }

    fn run(&self, args: &[&str]) -> (Option<i32>, String, String) {
        let out = self.command(args).output().expect("tender-stack runs");
        let text = |b| String::from_utf8(b).expect("UTF-8");
        (out.status.code(), text(out.stdout), text(out.stderr))
    }

    fn json(&self, args: &[&str]) -> (Option<i32>, JsonValue) {
        let mut all = vec!["--json"];
        all.extend(args);
        let (code, stdout, stderr) = self.run(&all);
        assert_eq!(stderr, "");
        (code, JsonValue::parse(&stdout).expect(&stdout))
    }

    fn calls(&self, command: &str) -> Vec<String> {
        fs::read_to_string(self.0.join("calls"))
            .unwrap_or_default()
            .lines()
            .filter(|l| l.split(' ').next() == Some(command))
            .map(str::to_owned)
            .collect()
    }
}

fn str_at<'a>(value: &'a JsonValue, path: &[&str]) -> &'a str {
    path.iter()
        .try_fold(value, |v, key| v.get(key))
        .and_then(JsonValue::as_str)
        .unwrap_or_else(|| panic!("{path:?} in {value:?}"))
}

fn error(host: &Host, args: &[&str]) -> (Option<i32>, String, String) {
    let (code, report) = host.json(args);
    assert_eq!(report.get("ok"), Some(&JsonValue::Bool(false)));
    let errors = report
        .get("errors")
        .and_then(JsonValue::as_array)
        .expect("errors");
    (
        code,
        str_at(&report, &["error_kind"]).into(),
        str_at(&errors[0], &["code"]).into(),
    )
}

#[test]
fn walks_a_host_to_ready() {
    let host = Host::new("ready");
    let (code, report) = host.json(&[]);
    assert_eq!(code, Some(10));
    assert_eq!(
        str_at(&report, &["pause", "reason"]),
        "seed_backup_required"
    );

    let (code, report) = host.json(&["--confirm-seed-backup"]);
    assert_eq!(code, Some(10));
    assert_eq!(str_at(&report, &["pause", "reason"]), "awaiting_funds");
    assert_eq!(
        str_at(&report, &["pause", "deposit_address"]),
        "bcrt1qdeposit"
    );
    let state = fs::read_to_string(host.0.join("state/state.json")).expect("state");
    assert!(state.contains("bcrt1qdeposit"), "{state}");
    host.json(&[]);
    assert_eq!(host.calls("onchain-receive").len(), 1);

    host.balance(1_000_000);
    host.put(
        "open-channel.out",
        r#"{"user_channel_id": "7", "funding_txo": "ab:0", "state": 1}"#,
    );
    let (code, report) = host.json(&[]);
    assert_eq!(code, Some(10));
    assert_eq!(
        str_at(&report, &["pause", "reason"]),
        "awaiting_confirmations"
    );
    assert_eq!(
        host.calls("connect-peer"),
        ["connect-peer connect-peer 02aa 127.0.0.1:9735"]
    );
    assert_eq!(
        host.calls("open-channel"),
        ["open-channel open-channel 02aa 127.0.0.1:9735 100000sat \
             --announce-channel --wait --wait-timeout 60"]
    );

    host.put(
        "list-channels.out",
        r#"{"channels": [{"counterparty_node_id": "02aa", "user_channel_id": "7",
            "funding_txo": {"txid": "ab", "vout": 0}, "confirmations": 6, "is_outbound": true,
            "is_channel_ready": true, "is_usable": true, "is_announced": true,
            "channel_shutdown_state": 1}]}"#,
    );
    let (code, report) = host.json(&[]);
    assert_eq!(code, Some(0));
    assert_eq!(str_at(&report, &["status"]), "ready");
    assert_eq!(report.get("pause"), Some(&JsonValue::Null));
    assert_eq!(str_at(&report, &["stages", "verify"]), "done");
    assert_eq!(
        report
            .get("lsps2")
            .and_then(|l| l.get("lsps2_ceiling_sats")),
        Some(&JsonValue::Int(500_000))
    );
    let (code, stdout, _) = host.run(&[]);
    assert_eq!(code, Some(0));
    assert!(
        stdout
            .starts_with("ready\nstages: sync=done seed=done channels=done fund=done verify=done"),
        "{stdout}"
    );
    assert_eq!(host.calls("open-channel").len(), 1);
}

#[test]
fn a_rejection_is_reported_and_not_retried() {
    let host = Host::new("rejected");
    host.balance(1_000_000);
    host.put(
        "open-channel.out",
        r#"{"user_channel_id": "7", "state": 3, "reason": {"kind": 1, "message": "m", "details":
            {"counterparty_force_closed": {"peer_msg":
            "chan size of 0.001 BTC is below min chan size of 0.002 BTC"}}}}"#,
    );
    host.put("open-channel.exit", "2");
    for _ in 0..2 {
        let (code, report) = host.json(&["--confirm-seed-backup"]);
        assert_eq!(code, Some(10));
        assert_eq!(
            str_at(&report, &["pause", "reason"]),
            "blocked_below_peer_min"
        );
    }
    assert_eq!(host.calls("open-channel").len(), 1);
}

fn read_line(child: &mut Child) -> String {
    let mut line = String::new();
    BufReader::new(child.stdout.as_mut().expect("piped"))
        .read_line(&mut line)
        .expect("a line");
    line
}

#[test]
fn watch_prints_a_line_as_it_changes_and_holds_the_lock() {
    let host = Host::new("watch");
    let mut child = host
        .command(&[
            "--watch",
            "--interval",
            "1",
            "--json",
            "--confirm-seed-backup",
        ])
        .stdout(Stdio::piped())
        .spawn()
        .expect("spawns");
    // Read while the run is still going: the address is not held in a buffer.
    let first = JsonValue::parse(&read_line(&mut child)).expect("one object a line");
    assert_eq!(
        str_at(&first, &["pause", "deposit_address"]),
        "bcrt1qdeposit"
    );

    let busy = error(&host, &[]);
    assert_eq!(busy, (Some(1), "lock_busy".into(), "lock_busy".into()));

    host.put(
        "open-channel.out",
        r#"{"user_channel_id": "7", "state": 3, "reason": {"kind": 1, "message": "gone"}}"#,
    );
    host.put("open-channel.exit", "2");
    host.balance(1_000_000);
    let status = child.wait().expect("ends at a pause it cannot wait out");
    assert_eq!(status.code(), Some(10));
    let mut rest = String::new();
    child
        .stdout
        .take()
        .expect("piped")
        .read_to_string(&mut rest)
        .expect("UTF-8");
    let reasons: Vec<_> = rest
        .lines()
        .map(|l| str_at(&JsonValue::parse(l).expect(l), &["pause", "reason"]).to_owned())
        .collect();
    assert_eq!(reasons, ["open_failed"]);
}

#[test]
fn errors_name_their_kind() {
    let host = Host::new("errors");
    let usage = |code: &str| (Some(2), "usage".to_owned(), code.to_owned());
    assert_eq!(error(&host, &["--nope"]), usage("unknown_argument"));
    assert_eq!(
        error(&host, &["--retry-peer", "02cc"]),
        usage("unknown_peer")
    );
    assert_eq!(
        error(&host, &["--reopen-peer", PEER]),
        usage("wrong_peer_state")
    );

    host.put("tender-stack.exit", "2");
    assert_eq!(
        error(&host, &[]),
        (Some(1), "runtime".into(), "command_failed".into())
    );

    fs::write(host.0.join("state/state.json"), "{").expect("write");
    assert_eq!(
        error(&host, &[]),
        (Some(1), "corrupt_state".into(), "corrupt_state".into())
    );

    let (code, stdout, stderr) = host.run(&["--manifest", "/nonexistent"]);
    assert_eq!((code, stdout.as_str()), (Some(1), ""));
    assert!(
        stderr.starts_with("tender-stack bootstrap: cannot use the manifest /nonexistent: "),
        "{stderr}"
    );
}

#[test]
fn the_state_directory_is_the_flag_over_the_manifest() {
    let host = Host::new("state-dir");
    let other = host.0.join("other");
    host.json(&[
        "--confirm-seed-backup",
        "--state-dir",
        other.to_str().expect("UTF-8"),
    ]);
    let mode = fs::metadata(&other).expect("made").permissions().mode();
    assert_eq!(mode & 0o777, 0o700);
    assert!(other.join("state.json").exists());
    assert!(!host.0.join("state").exists());
    assert!(File::open(other.join("lock")).is_ok());
}
