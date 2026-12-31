//! Spec: specs/deployment-and-bootstrap.md: `tender-stack`, one command over the deployment's tools.

use std::ffi::OsString;
use std::io::{self, Write as _};
use std::path::PathBuf;
use std::process::ExitCode;

use clap::error::ErrorKind;
use clap::{Args, Parser, Subcommand};
use tender_stack_bootstrap::cli::{
    DEFAULT_FEE_BUFFER, DEFAULT_INTERVAL, MAX_FEE_BUFFER, MAX_INTERVAL, Options,
};
use tender_stack_bootstrap::engine::Startup;
use tender_stack_init::app::Frontend;
use tender_stack_status::OutputFormat;
use tender_stack_status::manifest::{ManifestError, ManifestErrorKind};

mod usage;

const VERSION: &str = env!("CARGO_PKG_VERSION");
const SKILL: &str = include_str!(env!("TENDER_STACK_SKILL_PATH"));
const BOOTSTRAP_MANIFEST: &str = "/etc/tender-stack/bootstrap.json";
const STATUS_MANIFEST_ENV: &str = "TENDER_STACK_STATUS_MANIFEST";

#[derive(Parser)]
#[command(
    name = "tender-stack",
    version,
    about = "Set up and watch a Lightning service provider deployment",
    // Its page for `init` would list no flags.
    disable_help_subcommand = true,
    after_help = "AI agents: run `tender-stack skill` first for the agent deployment workflow."
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Create a deployment's repository or tender-stack.toml (`tender-stack init --help`)
    #[command(disable_help_flag = true)]
    Init {
        // Read by tender-stack-init's parser, which owns these flags.
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Take this host's deployment to ready, pausing where only a human can act
    #[command(
        after_help = "Exit status: 0 ready, 10 paused, 1 runtime, lock or state error, \
        2 usage error."
    )]
    Bootstrap(Bootstrap),
    /// Report the health and state of the enabled services
    Status(Status),
    /// Print the deployment workflow for AI agents
    Skill,
}

#[derive(Args)]
struct Bootstrap {
    /// One pass, then exit (default)
    #[arg(long, conflicts_with = "watch")]
    once: bool,
    /// Repeat until ready or a pause that needs you
    #[arg(long)]
    watch: bool,
    /// Seconds between passes with --watch, 1 to 3600 [default: 15]
    #[arg(long, value_name = "SECS", requires = "watch",
        value_parser = clap::value_parser!(u64).range(1..=MAX_INTERVAL))]
    interval: Option<u64>,
    /// Record that the node's seed is backed up
    #[arg(long)]
    confirm_seed_backup: bool,
    /// On-chain fee allowance per channel, 1 to 10000000
    #[arg(long, value_name = "SATS", default_value_t = DEFAULT_FEE_BUFFER,
        value_parser = clap::value_parser!(u64).range(1..=MAX_FEE_BUFFER))]
    fee_buffer_sats: u64,
    /// Open again after a failed or unresolved attempt (repeatable)
    #[arg(long, value_name = "PUBKEY")]
    retry_peer: Vec<String>,
    /// Open again after the peer's channel closed (repeatable)
    #[arg(long, value_name = "PUBKEY")]
    reopen_peer: Vec<String>,
    /// Print JSON, one object per line
    #[arg(long)]
    json: bool,
    /// Default: $TENDER_STACK_BOOTSTRAP_MANIFEST, else /etc/tender-stack/bootstrap.json
    #[arg(long, value_name = "PATH")]
    manifest: Option<PathBuf>,
    /// Default: the manifest's
    #[arg(long, value_name = "PATH")]
    state_dir: Option<PathBuf>,
}

#[derive(Args)]
struct Status {
    /// Print the report as JSON
    #[arg(long)]
    json: bool,
    /// Print the report as Prometheus metrics
    #[arg(long, conflicts_with_all = ["json", "pairing"])]
    prometheus: bool,
    /// Print copy-pasteable client pairing endpoints
    #[arg(long)]
    pairing: bool,
    /// Exit 1 when anything is unhealthy
    #[arg(long)]
    check: bool,
    /// Default: $TENDER_STACK_STATUS_MANIFEST, else /etc/tender-stack/status.json
    #[arg(long, value_name = "PATH")]
    manifest: Option<PathBuf>,
}

fn emit(text: &str) -> ExitCode {
    let mut out = io::stdout().lock();
    match out.write_all(text.as_bytes()).and_then(|()| out.flush()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("tender-stack: cannot write to stdout: {e}");
            ExitCode::FAILURE
        }
    }
}

fn init(args: Vec<OsString>) -> ExitCode {
    let frontend = Frontend {
        program: "tender-stack init",
        version: VERSION,
        help: || tender_stack_init::cli::HELP.to_owned(),
        usage: usage::init,
    };
    tender_stack_init::app::run(&frontend, args)
}

fn distinct(mut peers: Vec<String>) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    peers.retain(|p| seen.insert(p.clone()));
    peers
}

fn options(flags: Bootstrap, env_manifest: Option<PathBuf>) -> Options {
    Options {
        watch: flags
            .watch
            .then(|| flags.interval.unwrap_or(DEFAULT_INTERVAL)),
        fee_buffer_sats: flags.fee_buffer_sats,
        startup: Startup {
            confirm_seed_backup: flags.confirm_seed_backup,
            retry: distinct(flags.retry_peer),
            reopen: distinct(flags.reopen_peer),
        },
        json: flags.json,
        manifest: flags
            .manifest
            .or(env_manifest)
            .unwrap_or_else(|| BOOTSTRAP_MANIFEST.into()),
        state_dir: flags.state_dir,
    }
}

fn bootstrap(flags: Bootstrap) -> ExitCode {
    let env = std::env::var_os(tender_stack_bootstrap::app::MANIFEST_ENV).map(PathBuf::from);
    let options = options(flags, env);
    match tender_stack_bootstrap::app::run(&options) {
        Ok(code) => ExitCode::from(code),
        Err(e) => tender_stack_bootstrap::app::fail("tender-stack bootstrap", &e, options.json),
    }
}

fn status(flags: Status) -> ExitCode {
    let path = flags
        .manifest
        .or_else(|| std::env::var_os(STATUS_MANIFEST_ENV).map(PathBuf::from));
    let format = match (flags.pairing, flags.json, flags.prometheus) {
        (_, _, true) => OutputFormat::Prometheus,
        (true, true, false) => OutputFormat::PairingJson,
        (true, false, false) => OutputFormat::Pairing,
        (false, true, false) => OutputFormat::Json,
        (false, false, false) => OutputFormat::Table,
    };
    match tender_stack_status::run_from_manifest(path.as_deref(), format, flags.check) {
        Ok(run) => match emit(&format!("{}\n", run.stdout)) {
            ExitCode::SUCCESS => ExitCode::from(run.exit_code),
            failed => failed,
        },
        Err(e) => {
            let message = status_message(&e);
            if flags.json {
                emit(&format!("{}\n", usage::failure("manifest", &message)));
            } else {
                eprintln!("tender-stack status: {message}");
            }
            ExitCode::FAILURE
        }
    }
}

fn status_message(error: &ManifestError) -> String {
    match error.kind {
        ManifestErrorKind::Read {
            kind: io::ErrorKind::NotFound,
            ..
        } => format!("{error}: set services.tender-stack.status.enable = true on this host"),
        _ => error.to_string(),
    }
}

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().collect();
    // Ahead of clap, which drops a leading `--` from what it passes on.
    if args.get(1).is_some_and(|a| a == "init") {
        return init(args[2..].to_vec());
    }
    match Cli::try_parse_from(&args) {
        Ok(cli) => match cli.command {
            Command::Init { args } => init(args),
            Command::Bootstrap(flags) => bootstrap(flags),
            Command::Status(flags) => status(flags),
            Command::Skill => emit(SKILL),
        },
        // clap's own rendering quotes the command line, which may hold a secret.
        Err(e) => match e.kind() {
            ErrorKind::DisplayHelp | ErrorKind::DisplayVersion => emit(&e.to_string()),
            _ => usage::refuse(&e, args.get(1..).unwrap_or_default()),
        },
    }
}

#[cfg(test)]
mod tests;
