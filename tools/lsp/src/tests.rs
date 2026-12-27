use clap::CommandFactory as _;

use super::*;

fn parsed(args: &[&str]) -> Bootstrap {
    match Cli::try_parse_from(["lsp", "bootstrap"].iter().chain(args)) {
        Ok(Cli {
            command: Command::Bootstrap(flags),
        }) => flags,
        _ => panic!("{args:?}"),
    }
}

/// `lsp bootstrap` and `lsp-bootstrap` read the same command line alike.
#[test]
fn bootstrap_flags_mean_what_lsp_bootstrap_means() {
    let lines: [&[&str]; 3] = [
        &["--manifest", "m"],
        &["--watch", "--manifest=m", "--fee-buffer-sats", "1"],
        &[
            "--watch",
            "--interval=3600",
            "--confirm-seed-backup",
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
        ],
    ];
    for line in lines {
        let args: Vec<String> = line.iter().map(|a| (*a).to_owned()).collect();
        let expected = match lsp_bootstrap::cli::parse(&args) {
            Ok(lsp_bootstrap::cli::Command::Run(options)) => options,
            other => panic!("{line:?}: {other:?}"),
        };
        assert_eq!(options(parsed(line), None), expected, "{line:?}");
    }
}

#[test]
fn the_manifest_is_the_flag_then_the_variable_then_the_default() {
    let manifest =
        |args: &[&str], env: Option<&str>| options(parsed(args), env.map(PathBuf::from)).manifest;
    assert_eq!(manifest(&["--manifest", "f"], Some("e")), Some("f".into()));
    assert_eq!(manifest(&[], Some("e")), Some("e".into()));
    assert_eq!(manifest(&[], None), Some("/etc/lsp/bootstrap.json".into()));
}

#[test]
fn the_command_tree_is_well_formed() {
    Cli::command().debug_assert();
}
