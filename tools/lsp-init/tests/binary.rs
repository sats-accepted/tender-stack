//! Spec 11: what `lsp-init` leaves on disk and how it exits.

use std::fs;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("lsp-init-{name}-{}", std::process::id()));
        fs::create_dir(&dir).expect("a new directory");
        Self(dir)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn run(dir: &Scratch, args: &[&str]) -> (Option<i32>, String, String) {
    let Output {
        status,
        stdout,
        stderr,
    } = Command::new(env!("CARGO_BIN_EXE_lsp-init"))
        .args(args)
        .current_dir(&dir.0)
        .stdin(Stdio::null())
        .output()
        .expect("lsp-init runs");
    let text = |b| String::from_utf8(b).expect("UTF-8");
    (status.code(), text(stdout), text(stderr))
}

const PRIVATE: [&str; 6] = [
    "--non-interactive",
    "--toml-only",
    "--profile",
    "private-node",
    "--network",
    "regtest",
];

#[test]
fn writes_a_new_file_once() {
    let dir = Scratch::new("once");
    assert_eq!(run(&dir, &PRIVATE), (Some(0), String::new(), String::new()));
    let path = dir.0.join("lsp.toml");
    let written = fs::read_to_string(&path).expect("lsp.toml");
    assert!(
        written.contains("profile = \"private-node\"\n"),
        "{written}"
    );

    fs::write(&path, "edited").expect("writes");
    assert_eq!(
        run(&dir, &PRIVATE),
        (
            Some(1),
            String::new(),
            "lsp-init: refusing to overwrite lsp.toml\n".into()
        )
    );
    assert_eq!(fs::read_to_string(&path).expect("lsp.toml"), "edited");
}

#[test]
fn refuses_a_symlink() {
    let dir = Scratch::new("symlink");
    std::os::unix::fs::symlink("elsewhere", dir.0.join("lsp.toml")).expect("a link");
    assert_eq!(run(&dir, &PRIVATE).0, Some(1));
    assert!(!dir.0.join("elsewhere").exists());
}

#[test]
fn an_invalid_deployment_writes_nothing() {
    let dir = Scratch::new("invalid");
    let mut args = PRIVATE.to_vec();
    args[5] = "mainnet";
    let (code, stdout, stderr) = run(&dir, &args);
    assert_eq!((code, stdout.as_str()), (Some(1), ""));
    assert_eq!(
        stderr,
        "lsp-init: network mainnet is not offered with profile private-node: ldk-server has no mainnet instance\n"
    );
    assert!(!dir.0.join("lsp.toml").exists());
}

#[test]
fn a_usage_error_exits_2() {
    let dir = Scratch::new("usage");
    assert_eq!(
        run(&dir, &["--toml-only"]),
        (
            Some(2),
            String::new(),
            "lsp-init: --non-interactive is required: lsp-init asks no questions\n".into()
        )
    );
}

#[test]
fn stdout_carries_the_file_and_stderr_the_warnings() {
    let dir = Scratch::new("stdout");
    let mut args = PRIVATE.to_vec();
    args.insert(2, "-");
    args.extend(["--node-bind", "0.0.0.0"]);
    let (code, stdout, stderr) = run(&dir, &args);
    assert_eq!(code, Some(0));
    assert!(
        stdout.ends_with("[node]\nbind_address = \"0.0.0.0\"\n"),
        "{stdout}"
    );
    assert_eq!(
        stderr,
        "lsp-init: warning: node.bind_address listens beyond loopback with no firewall_interfaces: the port stays closed until opened\n"
    );
}
