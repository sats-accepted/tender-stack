//! Spec: specs/deployment-and-bootstrap.md: shell tests for atomic `last-run.json` and `ldk-server-cli` execution.

use std::os::unix::fs::symlink;

use super::*;

struct Scratch(PathBuf);

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

impl Scratch {
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!(
            "tender-stack-utxo-pool-{name}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}

#[test]
fn writes_status_file_atomically_and_allows_symlinked_parent_dir() {
    let dir = Scratch::new("status-file");
    let real_state = dir.0.join("private");
    fs::create_dir(&real_state).unwrap();
    let linked_state = dir.0.join("state");
    symlink(&real_state, &linked_state).unwrap();

    let status_path = linked_state.join("last-run.json");
    write_status_file(&status_path, r#"{"version":1,"blocked":false}"#).unwrap();
    assert_eq!(
        fs::read_to_string(&status_path).unwrap(),
        "{\"version\":1,\"blocked\":false}\n"
    );
    let mode = fs::metadata(&status_path).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o644);

    write_status_file(&status_path, r#"{"version":1,"blocked":true}"#).unwrap();
    assert_eq!(
        fs::read_to_string(&status_path).unwrap(),
        "{\"version\":1,\"blocked\":true}\n"
    );
}

#[test]
fn refuses_symlink_target_status_file() {
    let dir = Scratch::new("status-symlink");
    let victim = dir.0.join("victim");
    fs::write(&victim, "untouched").unwrap();
    let link = dir.0.join("last-run.json");
    symlink(&victim, &link).unwrap();

    let err = write_status_file(&link, "{}").unwrap_err();
    assert!(
        matches!(err, Error::StatusFileIo { ref cause, .. } if cause == "it is a symlink"),
        "{err:?}"
    );
    assert_eq!(fs::read_to_string(&victim).unwrap(), "untouched");
}

#[test]
fn command_timeout_and_exit_errors_are_structured() {
    let err = run_within(
        Path::new("/bin/sh"),
        &[OsString::from("-c"), OsString::from("exec sleep 30")],
        Duration::from_millis(300),
        1,
        true,
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CliTimedOut {
                may_have_broadcast: true,
                ..
            }
        ),
        "{err:?}"
    );

    let err = run_within(
        Path::new("/bin/sh"),
        &[
            OsString::from("-c"),
            OsString::from(
                "echo 'ldk-server-cli-regtest: run as root or ldk-server-regtest' >&2; exit 1",
            ),
        ],
        Duration::from_secs(5),
        5,
        true,
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CliExit {
                code: 1,
                may_have_broadcast: false,
                ..
            }
        ),
        "{err:?}"
    );

    let err = run_within(
        Path::new("/bin/sh"),
        &[
            OsString::from("-c"),
            OsString::from("echo 'stdout only'; exit 1"),
        ],
        Duration::from_secs(5),
        5,
        true,
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CliExit {
                code: 1,
                may_have_broadcast: true,
                ..
            }
        ),
        "{err:?}"
    );

    let err = run_within(
        Path::new("/bin/sh"),
        &[
            OsString::from("-c"),
            OsString::from(
                "echo 'bash: warning: setlocale: LC_ALL' >&2; echo 'Error (Internal Server Error): Failed to persist data.' >&2; exit 1",
            ),
        ],
        Duration::from_secs(5),
        5,
        true,
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CliExit {
                code: 1,
                ref stderr,
                may_have_broadcast: true,
                ..
            } if stderr == "Error (Internal Server Error): Failed to persist data."
        ),
        "{err:?}"
    );

    let err = run_within(
        Path::new("/bin/sh"),
        &[
            OsString::from("-c"),
            OsString::from(
                "echo 'bash: warning: setlocale: LC_ALL' >&2; echo 'Error (Invalid Request): UTXO splitting is disabled: [wallet.utxo_split].enabled = false in server config.' >&2; exit 1",
            ),
        ],
        Duration::from_secs(5),
        5,
        true,
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CliExit {
                code: 1,
                ref stderr,
                may_have_broadcast: false,
                ..
            } if stderr.starts_with("Error (Invalid Request): UTXO splitting is disabled")
        ),
        "{err:?}"
    );
    assert!(
        err.to_string()
            .contains("enable [utxo_pool] in tender-stack.toml"),
        "{err}"
    );

    let err = run_within(
        Path::new("/bin/sh"),
        &[
            OsString::from("-c"),
            OsString::from(
                "echo 'bash: warning: setlocale: LC_ALL: cannot change locale' >&2; echo 'ldk-server-cli-regtest: run as root or ldk-server-regtest' >&2; exit 1",
            ),
        ],
        Duration::from_secs(5),
        5,
        true,
    )
    .unwrap_err();
    assert!(
        matches!(
            err,
            Error::CliExit {
                code: 1,
                ref stderr,
                may_have_broadcast: false,
                ..
            } if stderr == "ldk-server-cli-regtest: run as root or ldk-server-regtest"
        ),
        "{err:?}"
    );

    let ok = run_within(
        Path::new("/bin/sh"),
        &[
            OsString::from("-c"),
            OsString::from("printf '\\377\\376' >&2; printf '{\"ok\":true}'"),
        ],
        Duration::from_secs(5),
        5,
        true,
    )
    .unwrap();
    assert_eq!(ok, "{\"ok\":true}");

    let dir = Scratch::new("precheck");
    assert!(matches!(
        precheck_status_file(&dir.0),
        Err(Error::StatusFileIo { ref cause, .. }) if cause == "it is a directory"
    ));
    assert!(matches!(
        precheck_status_file(&dir.0.join("missing/last-run.json")),
        Err(Error::StatusFileIo {
            operation: "access parent of",
            ..
        })
    ));
}
