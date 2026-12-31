use clap::CommandFactory as _;

use super::*;

fn parsed(args: &[&str]) -> Bootstrap {
    match Cli::try_parse_from(["tender-stack", "bootstrap"].iter().chain(args)) {
        Ok(Cli {
            command: Command::Bootstrap(flags),
        }) => flags,
        _ => panic!("{args:?}"),
    }
}

#[test]
fn bootstrap_defaults_to_one_pass() {
    let defaults = options(parsed(&[]), None);
    assert_eq!(
        defaults,
        Options {
            watch: None,
            fee_buffer_sats: 2000,
            startup: Startup::default(),
            json: false,
            manifest: "/etc/tender-stack/bootstrap.json".into(),
            state_dir: None,
        }
    );
    assert_eq!(options(parsed(&["--once"]), None), defaults);
    assert_eq!(options(parsed(&["--watch"]), None).watch, Some(15));
}

#[test]
fn bootstrap_reads_every_flag() {
    let line = [
        "--watch",
        "--interval=3600",
        "--confirm-seed-backup",
        "--fee-buffer-sats",
        "1",
        "--retry-peer",
        "a",
        "--retry-peer",
        "b",
        "--retry-peer",
        "a",
        "--reopen-peer=c",
        "--json",
        "--manifest",
        "m",
        "--state-dir",
        "s",
    ];
    assert_eq!(
        options(parsed(&line), None),
        Options {
            watch: Some(3600),
            fee_buffer_sats: 1,
            startup: Startup {
                confirm_seed_backup: true,
                retry: vec!["a".into(), "b".into()],
                reopen: vec!["c".into()],
            },
            json: true,
            manifest: "m".into(),
            state_dir: Some("s".into()),
        }
    );
}

#[test]
fn the_manifest_is_the_flag_then_the_variable_then_the_default() {
    let manifest =
        |args: &[&str], env: Option<&str>| options(parsed(args), env.map(PathBuf::from)).manifest;
    assert_eq!(
        manifest(&["--manifest", "f"], Some("e")),
        PathBuf::from("f")
    );
    assert_eq!(manifest(&[], Some("e")), PathBuf::from("e"));
    assert_eq!(
        manifest(&[], None),
        PathBuf::from("/etc/tender-stack/bootstrap.json")
    );
}

#[test]
fn the_command_tree_is_well_formed() {
    Cli::command().debug_assert();
}
