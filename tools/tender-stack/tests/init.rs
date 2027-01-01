//! Spec: specs/deployment-and-bootstrap.md: what `tender-stack init` leaves on disk and how it exits.

use std::ffi::{CStr, c_char, c_int};
use std::fs;
use std::io::{IsTerminal, Write};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};

unsafe extern "C" {
    fn grantpt(fd: c_int) -> c_int;
    fn unlockpt(fd: c_int) -> c_int;
    fn ptsname_r(fd: c_int, buf: *mut c_char, buflen: usize) -> c_int;
}

fn open_pty() -> (fs::File, fs::File) {
    let master = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open("/dev/ptmx")
        .expect("open /dev/ptmx");
    let fd = master.as_raw_fd();
    let mut name = [0 as c_char; 128];
    // SAFETY: fd is an open PTY master and name is a valid writable buffer of length 128.
    unsafe {
        assert_eq!(
            grantpt(fd),
            0,
            "grantpt: {}",
            std::io::Error::last_os_error()
        );
        assert_eq!(
            unlockpt(fd),
            0,
            "unlockpt: {}",
            std::io::Error::last_os_error()
        );
        let rc = ptsname_r(fd, name.as_mut_ptr(), name.len());
        assert_eq!(
            rc,
            0,
            "ptsname_r: {}",
            std::io::Error::from_raw_os_error(rc)
        );
    }
    // SAFETY: ptsname_r NUL-terminates the slave path inside name on success.
    let slave_path = unsafe { CStr::from_ptr(name.as_ptr()) }
        .to_str()
        .expect("UTF-8 PTY path");
    let slave = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(slave_path)
        .expect("open PTY slave");
    assert!(slave.is_terminal(), "PTY slave must report as a terminal");
    (master, slave)
}

struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "tender-stack-cli-init-{name}-{}",
            std::process::id()
        ));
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
    } = Command::new(env!("CARGO_BIN_EXE_tender-stack"))
        .arg("init")
        .args(args)
        .current_dir(&dir.0)
        .stdin(Stdio::null())
        .output()
        .expect("tender-stack runs");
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
    assert_eq!(
        run(&dir, &PRIVATE),
        (
            Some(0),
            String::new(),
            "tender-stack init: wrote tender-stack.toml\n".into()
        )
    );
    let path = dir.0.join("tender-stack.toml");
    let written = fs::read_to_string(&path).expect("tender-stack.toml");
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
            "tender-stack init: refusing to overwrite tender-stack.toml\n".into()
        )
    );
    assert_eq!(
        fs::read_to_string(&path).expect("tender-stack.toml"),
        "edited"
    );
}

#[test]
fn refuses_a_symlink() {
    let dir = Scratch::new("symlink");
    std::os::unix::fs::symlink("elsewhere", dir.0.join("tender-stack.toml")).expect("a link");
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
        "tender-stack init: network mainnet is not offered with profile private-node: ldk-server has no mainnet instance\n"
    );
    assert!(!dir.0.join("tender-stack.toml").exists());
}

#[test]
fn a_usage_error_exits_2() {
    let dir = Scratch::new("usage");
    assert_eq!(
        run(&dir, &[]),
        (
            Some(2),
            String::new(),
            "tender-stack init: name the directory to create, or pass --toml-only\n".into()
        )
    );
}

#[test]
fn questions_need_a_terminal() {
    let dir = Scratch::new("tty");
    for args in [&["repo"][..], &["--toml-only"]] {
        assert_eq!(
            run(&dir, args),
            (
                Some(2),
                String::new(),
                "tender-stack init: standard input is not a terminal: pass --non-interactive\n"
                    .into()
            )
        );
    }
    assert!(!dir.0.join("repo").exists());
    assert!(!dir.0.join("tender-stack.toml").exists());
}

#[test]
fn questions_run_on_a_terminal() {
    let dir = Scratch::new("pty");
    let (mut master, slave) = open_pty();
    let child = Command::new(env!("CARGO_BIN_EXE_tender-stack"))
        .args(["init", "--toml-only"])
        .current_dir(&dir.0)
        .stdin(Stdio::from(slave))
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .expect("tender-stack runs");
    // Trailing Ctrl-D prevents a hang if an extra prompt is added.
    master
        .write_all(b"1\nregtest\n\n\ny\n\x04")
        .expect("writes answers to PTY");
    master.flush().expect("flushes PTY");
    let Output {
        status,
        stdout,
        stderr,
    } = child.wait_with_output().expect("tender-stack exits");
    drop(master);

    let stdout = String::from_utf8(stdout).expect("UTF-8 stdout");
    let stderr = String::from_utf8(stderr).expect("UTF-8 stderr");
    assert_eq!(status.code(), Some(0), "stderr:\n{stderr}");
    assert_eq!(stdout, "");
    assert!(
        !stderr.contains("standard input is not a terminal"),
        "{stderr}"
    );
    assert!(stderr.contains("Profile (number or name): "), "{stderr}");
    assert!(stderr.contains("[1/4] Network\n"), "{stderr}");
    assert!(stderr.contains("[4/4] Review\n"), "{stderr}");
    assert!(stderr.contains("Write this deployment [Y/n]: "), "{stderr}");
    assert!(
        stderr.ends_with("tender-stack init: wrote tender-stack.toml\n"),
        "{stderr}"
    );

    let written = fs::read_to_string(dir.0.join("tender-stack.toml")).expect("tender-stack.toml");
    let mut expected_args = PRIVATE.to_vec();
    expected_args.insert(2, "-");
    let (code, expected, _) = run(&dir, &expected_args);
    assert_eq!(code, Some(0));
    assert_eq!(written, expected);
}

fn scaffold<'a>(profile: &'a str, rest: &[&'a str]) -> Vec<&'a str> {
    let mut args = vec![
        "repo",
        "--non-interactive",
        "--network",
        "regtest",
        "--profile",
        profile,
    ];
    if profile == "full-lsp" {
        args.extend(["--lsps2-preset", "default"]);
    }
    args.extend(rest);
    args
}

#[test]
fn a_scaffold_ignores_git_variables() {
    let dir = Scratch::new("git-env");
    let output = Command::new(env!("CARGO_BIN_EXE_tender-stack"))
        .arg("init")
        .args(scaffold("private-node", &[]))
        .current_dir(&dir.0)
        .env("GIT_DIR", dir.0.join("elsewhere"))
        .env("GIT_WORK_TREE", &dir.0)
        .env("GIT_INDEX_FILE", dir.0.join("index"))
        .stdin(Stdio::null())
        .output()
        .expect("tender-stack runs");
    assert!(output.status.success(), "{output:?}");
    assert!(dir.0.join("repo/.git/index").exists());
    assert!(!dir.0.join("elsewhere").exists());
    assert!(!dir.0.join("index").exists());
}

#[test]
fn a_fork_downgrade_needs_its_flag() {
    let dir = Scratch::new("fork");
    assert_eq!(run(&dir, &scaffold("full-lsp", &[])).0, Some(0));
    let path = dir.0.join("repo/tender-stack.toml");
    let full = fs::read_to_string(&path).expect("tender-stack.toml");

    let (code, _, stderr) = run(&dir, &scaffold("private-node", &["--force"]));
    assert_eq!(code, Some(1));
    assert!(
        stderr.starts_with(
            "tender-stack init: refusing to replace repo/tender-stack.toml: the existing file is full-lsp:"
        ),
        "{stderr}"
    );
    assert_eq!(fs::read_to_string(&path).expect("tender-stack.toml"), full);

    let allowed = scaffold("private-node", &["--force", "--allow-fork-downgrade"]);
    assert_eq!(run(&dir, &allowed).0, Some(0));
    let written = fs::read_to_string(&path).expect("tender-stack.toml");
    assert!(
        written.contains("profile = \"private-node\"\n"),
        "{written}"
    );
}

#[test]
fn toml_only_force_keeps_the_fork_guard() {
    let dir = Scratch::new("toml-fork");
    let path = dir.0.join("tender-stack.toml");
    fs::write(&path, "profile = \"full-lsp\"\n").expect("writes");
    let mut args = PRIVATE.to_vec();
    args.push("--force");
    assert_eq!(run(&dir, &args).0, Some(1));
    assert_eq!(
        fs::read_to_string(&path).expect("tender-stack.toml"),
        "profile = \"full-lsp\"\n"
    );
    args.push("--allow-fork-downgrade");
    assert_eq!(
        run(&dir, &args),
        (
            Some(0),
            String::new(),
            "tender-stack init: wrote tender-stack.toml\n".into()
        )
    );
}

#[test]
fn force_reports_untracked_kept_files() {
    let dir = Scratch::new("notice");
    fs::create_dir(dir.0.join("repo")).expect("a directory");
    fs::write(dir.0.join("repo/host.nix"), "{ }").expect("writes");
    assert_eq!(
        run(&dir, &scaffold("private-node", &["--force"])),
        (
            Some(0),
            String::new(),
            concat!(
                "tender-stack init: kept files that git does not track, which the flake cannot see. Add them with:\n",
                "  git -C repo add -f -- host.nix\n",
                "tender-stack init: wrote into repo, staged in git: .gitignore, README.md, flake.nix, justfile, vm.nix, tender-stack.toml\n",
                "Next:\n  cd repo\n  nix develop\n  just check\n  just vm\n",
                "For a real host, add its hardware-configuration.nix, then run `git add hardware-configuration.nix`.\n",
            )
            .into()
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
        stdout.contains("\n[node]\nbind_address = \"0.0.0.0\"\n"),
        "{stdout}"
    );
    assert_eq!(
        stderr,
        "tender-stack init: warning: node.bind_address listens beyond loopback with no firewall_interfaces: the port stays closed until opened\n"
    );
}

#[test]
fn a_scaffold_names_the_next_steps_and_the_secrets() {
    let dir = Scratch::new("next");
    let backup = [
        "--no-git",
        "--backup-posix",
        "/mnt/backup",
        "--backup-passphrase-file",
        "/run/secrets/passphrase",
    ];
    assert_eq!(
        run(&dir, &scaffold("wallet-backend", &backup)),
        (
            Some(0),
            String::new(),
            concat!(
                "tender-stack init: wrote into repo, not staged (--no-git): .gitignore, README.md, flake.nix, host.nix, justfile, vm.nix, tender-stack.toml\n",
                "Next:\n  cd repo\n  nix develop\n  just check\n  just vm\n",
                "Create these files on the target host before deploying to it:\n",
                "  /run/secrets/passphrase  (backup.encryption.passphrase_file)\n",
                "For a real host, add its hardware-configuration.nix, then run `git add hardware-configuration.nix`.\n",
            )
            .into()
        )
    );
}

#[test]
fn json_reports_a_scaffold() {
    let dir = Scratch::new("json-scaffold");
    fs::create_dir(dir.0.join("repo")).expect("a directory");
    fs::write(dir.0.join("repo/host.nix"), "{ }").expect("writes");
    let args = scaffold("private-node", &["--json", "--force"]);
    assert_eq!(
        run(&dir, &args),
        (
            Some(0),
            concat!(
                r#"{"ok":true,"mode":"scaffold","profile":"private-node","network":"regtest","path":"repo","#,
                r#""files_written":[".gitignore","README.md","flake.nix","justfile","vm.nix","tender-stack.toml"],"#,
                r#""files_kept":["host.nix"],"untracked_kept":["host.nix"],"git_initialized":true,"#,
                r#""warnings":[],"secret_paths":[],"#,
                r#""next_steps":["git -C repo add -f -- host.nix","cd repo","nix develop","just check","just vm","#,
                r#""For a real host, add its hardware-configuration.nix, then run `git add hardware-configuration.nix`."]}"#,
                "\n"
            )
            .into(),
            String::new()
        )
    );
}

#[test]
fn json_reports_a_file_and_its_warnings() {
    let dir = Scratch::new("json-file");
    let mut args = PRIVATE.to_vec();
    args.extend(["--json", "--node-bind", "0.0.0.0"]);
    assert_eq!(
        run(&dir, &args),
        (
            Some(0),
            concat!(
                r#"{"ok":true,"mode":"toml-only","profile":"private-node","network":"regtest","path":"tender-stack.toml","#,
                r#""files_written":["tender-stack.toml"],"files_kept":[],"untracked_kept":[],"git_initialized":false,"#,
                r#""warnings":[{"code":"closed_non_loopback","message":"node.bind_address listens beyond loopback with no firewall_interfaces: the port stays closed until opened"}],"#,
                r#""secret_paths":[],"next_steps":[]}"#,
                "\n"
            )
            .into(),
            String::new()
        )
    );
}

#[test]
fn json_errors_keep_the_exit_status() {
    let dir = Scratch::new("json-errors");
    let failed = |args: &[&str], code: i32, kind: &str, error: &str| {
        let (status, stdout, stderr) = run(&dir, args);
        assert_eq!((status, stderr.as_str()), (Some(code), ""), "{stdout}");
        assert_eq!(
            stdout,
            format!("{{\"ok\":false,\"error_kind\":\"{kind}\",\"errors\":[{error}]}}\n")
        );
    };
    let secret = scaffold(
        "wallet-backend",
        &[
            "--json",
            "--backup-posix",
            "/mnt/backup",
            "--backup-passphrase-file",
            "hunter2",
        ],
    );
    failed(
        &secret,
        1,
        "validation",
        r#"{"code":"invalid_secret_path","field":"backup.encryption.passphrase_file","message":"backup.encryption.passphrase_file must be an absolute path to a file"}"#,
    );
    failed(
        &["--bogus=hunter2", "--json"],
        2,
        "usage",
        r#"{"code":"unknown_flag","field":"--bogus","message":"unknown flag --bogus"}"#,
    );
    failed(
        &["--json", "--non-interactive", "repo", "hunter2"],
        2,
        "usage",
        r#"{"code":"unexpected_positional","field":null,"message":"unexpected argument at position 4"}"#,
    );
    failed(
        &["--json", "repo"],
        2,
        "usage",
        r#"{"code":"flag_requires","field":"--json","message":"--json requires --non-interactive"}"#,
    );
    let mut stdout_target = PRIVATE.to_vec();
    stdout_target.insert(2, "-");
    stdout_target.push("--json");
    failed(
        &stdout_target,
        2,
        "usage",
        r#"{"code":"conflicting_flags","field":"--json","message":"--json conflicts with --toml-only -"}"#,
    );
    assert!(!dir.0.join("repo").exists());

    assert_eq!(run(&dir, &scaffold("full-lsp", &[])).0, Some(0));
    failed(
        &scaffold("private-node", &["--json", "--force"]),
        1,
        "downgrade",
        r#"{"code":"fork_downgrade","field":null,"message":"refusing to replace repo/tender-stack.toml: the existing file is full-lsp: private-node selects upstream's ldk-server on state written by our fork, which is untested and unsafe and refused at runtime by the ldk-server state guard (specs/ldk-server-fork.md). Pass --allow-fork-downgrade only for a fresh host, or after exporting the seed, closing all channels, confirming no pending closure balances remain, sweeping on-chain funds, stopping ldk-server, and moving /var/lib/ldk-server-<network> aside (moving it with open channels can lose funds, and upstream's ldk-server refuses to start on existing fork state)"}"#,
    );
    failed(
        &scaffold("full-lsp", &["--json"]),
        1,
        "io",
        r#"{"code":"exists","field":null,"message":"refusing to overwrite repo/.gitignore, repo/README.md, repo/flake.nix, repo/host.nix, repo/justfile, repo/vm.nix, repo/tender-stack.toml"}"#,
    );
}
