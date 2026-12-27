//! Spec 12: the command line.

use std::path::PathBuf;

use crate::engine::Startup;
use crate::error::RunError;

pub const HELP: &str = "\
lsp-bootstrap: take this host's deployment to ready, pausing where only a human can act.

Usage: lsp-bootstrap [options]

  --once                   one pass, then exit (default)
  --watch                  repeat until ready or a pause that needs you
  --interval <secs>        seconds between passes with --watch, 1 to 3600 (default 15)
  --confirm-seed-backup    record that the node's seed is backed up
  --fee-buffer-sats <n>    on-chain fee allowance per channel, 1 to 10000000 (default 2000)
  --retry-peer <pubkey>    open again after a failed or unresolved attempt (repeatable)
  --reopen-peer <pubkey>   open again after the peer's channel closed (repeatable)
  --json                   print JSON, one object per line
  --manifest <path>        default: $LSP_BOOTSTRAP_MANIFEST
  --state-dir <path>       default: the manifest's
  --help, --version

Exit status: 0 ready, 10 paused, 1 runtime, lock or state error, 2 usage error.
";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Options {
    /// Seconds between passes, with `--watch`.
    pub watch: Option<u64>,
    pub fee_buffer_sats: u64,
    pub startup: Startup,
    pub json: bool,
    pub manifest: Option<PathBuf>,
    pub state_dir: Option<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Run(Options),
    Help,
    Version,
}

pub const DEFAULT_INTERVAL: u64 = 15;
pub const DEFAULT_FEE_BUFFER: u64 = 2000;
pub const MAX_INTERVAL: u64 = 3600;
pub const MAX_FEE_BUFFER: u64 = 10_000_000;

fn usage(code: &'static str, message: String) -> RunError {
    RunError::Usage { code, message }
}

fn once<T>(slot: &mut Option<T>, flag: &str, value: T) -> Result<(), RunError> {
    match slot.replace(value) {
        None => Ok(()),
        Some(_) => Err(usage("repeated_flag", format!("{flag} is given twice"))),
    }
}

fn bounded(flag: &str, value: &str, max: u64) -> Result<u64, RunError> {
    value
        .parse()
        .ok()
        .filter(|n| (1..=max).contains(n))
        .ok_or_else(|| {
            usage(
                "bad_value",
                format!("{flag} takes a whole number from 1 to {max}"),
            )
        })
}

pub fn parse(args: &[String]) -> Result<Command, RunError> {
    let mut args = args.iter();
    let mut startup = Startup::default();
    let (mut watch, mut run_once, mut json, mut confirm) = (None, None, None, None);
    let (mut interval, mut fee, mut manifest, mut state_dir) = (None, None, None, None);
    while let Some(arg) = args.next() {
        let (flag, attached) = match arg.split_once('=') {
            Some((flag, value)) if flag.starts_with("--") => (flag, Some(value.to_owned())),
            _ => (arg.as_str(), None),
        };
        let takes_value = matches!(
            flag,
            "--interval"
                | "--fee-buffer-sats"
                | "--retry-peer"
                | "--reopen-peer"
                | "--manifest"
                | "--state-dir"
        );
        let value = if takes_value {
            attached
                .or_else(|| args.next().cloned())
                .ok_or_else(|| usage("missing_value", format!("{flag} takes a value")))?
        } else if attached.is_some()
            && matches!(
                flag,
                "--help" | "--version" | "--once" | "--watch" | "--json" | "--confirm-seed-backup"
            )
        {
            return Err(usage("unexpected_value", format!("{flag} takes no value")));
        } else {
            String::new()
        };
        let repeatable = |list: &mut Vec<String>| {
            if !list.contains(&value) {
                list.push(value.clone());
            }
        };
        match flag {
            "--help" => return Ok(Command::Help),
            "--version" => return Ok(Command::Version),
            "--once" => once(&mut run_once, flag, ())?,
            "--watch" => once(&mut watch, flag, ())?,
            "--json" => once(&mut json, flag, ())?,
            "--confirm-seed-backup" => once(&mut confirm, flag, ())?,
            "--interval" => once(&mut interval, flag, bounded(flag, &value, MAX_INTERVAL)?)?,
            "--fee-buffer-sats" => once(&mut fee, flag, bounded(flag, &value, MAX_FEE_BUFFER)?)?,
            "--retry-peer" => repeatable(&mut startup.retry),
            "--reopen-peer" => repeatable(&mut startup.reopen),
            "--manifest" => once(&mut manifest, flag, PathBuf::from(&value))?,
            "--state-dir" => once(&mut state_dir, flag, PathBuf::from(&value))?,
            _ => {
                return Err(usage(
                    "unknown_argument",
                    format!("unknown argument {flag}"),
                ));
            }
        }
    }
    if watch.is_some() && run_once.is_some() {
        return Err(usage(
            "conflicting_flags",
            "--once and --watch contradict each other".into(),
        ));
    }
    if watch.is_none() && interval.is_some() {
        return Err(usage("missing_flag", "--interval needs --watch".into()));
    }
    startup.confirm_seed_backup = confirm.is_some();
    Ok(Command::Run(Options {
        watch: watch.map(|()| interval.unwrap_or(DEFAULT_INTERVAL)),
        fee_buffer_sats: fee.unwrap_or(DEFAULT_FEE_BUFFER),
        startup,
        json: json.is_some(),
        manifest,
        state_dir,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(args: &[&str]) -> Result<Command, RunError> {
        parse(&args.iter().map(|a| (*a).to_owned()).collect::<Vec<_>>())
    }

    fn options(args: &[&str]) -> Options {
        match parsed(args) {
            Ok(Command::Run(options)) => options,
            other => panic!("{args:?}: {other:?}"),
        }
    }

    fn refused(args: &[&str]) -> &'static str {
        match parsed(args) {
            Err(RunError::Usage { code, .. }) => code,
            other => panic!("{args:?}: {other:?}"),
        }
    }

    #[test]
    fn defaults_to_one_pass() {
        let defaults = options(&[]);
        assert_eq!(defaults.watch, None);
        assert_eq!(defaults.fee_buffer_sats, 2000);
        assert_eq!(defaults.startup, Startup::default());
        assert_eq!(options(&["--once"]), defaults);
    }

    #[test]
    fn reads_every_flag() {
        assert_eq!(
            options(&[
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
            ]),
            Options {
                watch: Some(3600),
                fee_buffer_sats: 1,
                startup: Startup {
                    confirm_seed_backup: true,
                    retry: vec!["a".into(), "b".into()],
                    reopen: vec!["c".into()],
                },
                json: true,
                manifest: Some("m".into()),
                state_dir: Some("s".into()),
            }
        );
        assert_eq!(options(&["--watch"]).watch, Some(15));
    }

    #[test]
    fn refuses_what_it_cannot_mean() {
        assert_eq!(refused(&["--once", "--watch"]), "conflicting_flags");
        assert_eq!(refused(&["--interval", "5"]), "missing_flag");
        assert_eq!(refused(&["--watch", "--interval", "0"]), "bad_value");
        assert_eq!(refused(&["--watch", "--interval", "3601"]), "bad_value");
        assert_eq!(refused(&["--fee-buffer-sats", "10000001"]), "bad_value");
        assert_eq!(refused(&["--fee-buffer-sats", "0"]), "bad_value");
        assert_eq!(refused(&["--retry-peer"]), "missing_value");
        assert_eq!(refused(&["--json=yes"]), "unexpected_value");
        assert_eq!(refused(&["--json", "--json"]), "repeated_flag");
        assert_eq!(refused(&["run"]), "unknown_argument");
        assert_eq!(refused(&["--unknown=foo"]), "unknown_argument");
    }
}
