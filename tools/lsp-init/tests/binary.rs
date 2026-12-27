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
    assert_eq!(
        run(&dir, &PRIVATE),
        (Some(0), String::new(), "lsp-init: wrote lsp.toml\n".into())
    );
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
        run(&dir, &[]),
        (
            Some(2),
            String::new(),
            "lsp-init: name the directory to create, or pass --toml-only\n".into()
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
                "lsp-init: standard input is not a terminal: pass --non-interactive\n".into()
            )
        );
    }
    assert!(!dir.0.join("repo").exists());
    assert!(!dir.0.join("lsp.toml").exists());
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
    let output = Command::new(env!("CARGO_BIN_EXE_lsp-init"))
        .args(scaffold("private-node", &[]))
        .current_dir(&dir.0)
        .env("GIT_DIR", dir.0.join("elsewhere"))
        .env("GIT_WORK_TREE", &dir.0)
        .env("GIT_INDEX_FILE", dir.0.join("index"))
        .stdin(Stdio::null())
        .output()
        .expect("lsp-init runs");
    assert!(output.status.success(), "{output:?}");
    assert!(dir.0.join("repo/.git/index").exists());
    assert!(!dir.0.join("elsewhere").exists());
    assert!(!dir.0.join("index").exists());
}

#[test]
fn a_fork_downgrade_needs_its_flag() {
    let dir = Scratch::new("fork");
    assert_eq!(run(&dir, &scaffold("full-lsp", &[])).0, Some(0));
    let path = dir.0.join("repo/lsp.toml");
    let full = fs::read_to_string(&path).expect("lsp.toml");

    let (code, _, stderr) = run(&dir, &scaffold("private-node", &["--force"]));
    assert_eq!(code, Some(1));
    assert!(
        stderr.starts_with(
            "lsp-init: refusing to replace repo/lsp.toml: the existing file is full-lsp:"
        ),
        "{stderr}"
    );
    assert_eq!(fs::read_to_string(&path).expect("lsp.toml"), full);

    let allowed = scaffold("private-node", &["--force", "--allow-fork-downgrade"]);
    assert_eq!(run(&dir, &allowed).0, Some(0));
    let written = fs::read_to_string(&path).expect("lsp.toml");
    assert!(
        written.contains("profile = \"private-node\"\n"),
        "{written}"
    );
}

#[test]
fn toml_only_force_keeps_the_fork_guard() {
    let dir = Scratch::new("toml-fork");
    let path = dir.0.join("lsp.toml");
    fs::write(&path, "profile = \"full-lsp\"\n").expect("writes");
    let mut args = PRIVATE.to_vec();
    args.push("--force");
    assert_eq!(run(&dir, &args).0, Some(1));
    assert_eq!(
        fs::read_to_string(&path).expect("lsp.toml"),
        "profile = \"full-lsp\"\n"
    );
    args.push("--allow-fork-downgrade");
    assert_eq!(
        run(&dir, &args),
        (Some(0), String::new(), "lsp-init: wrote lsp.toml\n".into())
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
                "lsp-init: kept files that git does not track, which the flake cannot see. Add them with:\n",
                "  git -C repo add -f -- host.nix\n",
                "lsp-init: wrote into repo, staged in git: .gitignore, README.md, flake.nix, justfile, vm.nix, lsp.toml\n",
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
        "lsp-init: warning: node.bind_address listens beyond loopback with no firewall_interfaces: the port stays closed until opened\n"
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
                "lsp-init: wrote into repo, not staged (--no-git): .gitignore, README.md, flake.nix, host.nix, justfile, vm.nix, lsp.toml\n",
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
fn skill_is_printed_verbatim() {
    let dir = Scratch::new("skill");
    let skill = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../skills/deploy-lsp/SKILL.md"
    );
    // The package's source holds this crate alone; checks/init-roundtrip.nix compares there.
    let (code, stdout, stderr) = run(&dir, &["--skill"]);
    assert_eq!((code, stderr.as_str()), (Some(0), ""));
    match fs::read_to_string(skill) {
        Ok(expected) => assert_eq!(stdout, expected),
        Err(e) => assert_eq!(e.kind(), std::io::ErrorKind::NotFound, "{skill}: {e}"),
    }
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
                r#""files_written":[".gitignore","README.md","flake.nix","justfile","vm.nix","lsp.toml"],"#,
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
                r#"{"ok":true,"mode":"toml-only","profile":"private-node","network":"regtest","path":"lsp.toml","#,
                r#""files_written":["lsp.toml"],"files_kept":[],"untracked_kept":[],"git_initialized":false,"#,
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
        r#"{"code":"fork_downgrade","field":null,"message":"refusing to replace repo/lsp.toml: the existing file is full-lsp: private-node may run upstream's ldk-server over the state of our fork, which is untested and unsafe (spec 05). Pass --allow-fork-downgrade to write it anyway"}"#,
    );
    failed(
        &scaffold("full-lsp", &["--json"]),
        1,
        "io",
        r#"{"code":"exists","field":null,"message":"refusing to overwrite repo/.gitignore, repo/README.md, repo/flake.nix, repo/host.nix, repo/justfile, repo/vm.nix, repo/lsp.toml"}"#,
    );
}
