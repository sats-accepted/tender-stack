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
use tender_stack_status::manifest::{ManifestError, ManifestErrorKind};
use tender_stack_status::{ExitMode, OutputFormat};
use tender_stack_utxo_pool::{
    DirectTarget as UtxoPoolDirectTarget, Mode as UtxoPoolMode, Options as UtxoPoolOptions,
    Target as UtxoPoolTarget,
};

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
    #[command(
        after_help = "Exit status: 0 ok (or healthy with --check, healthy and synced with --ready), \
            1 manifest error, unhealthy (--check), or not ready (--ready), 2 usage error.\n\
            Run as root for --ready so service probes (bitcoind, ldk-server, rgs, vss backups) can be read."
    )]
    Status(Status),
    /// Split LSPS2 funding coins (broadcasts and spends fees unless --inspect or --dry-run)
    #[command(
        long_about = "Inspect confirmed LSPS2 funding coins or run one server-governed internal UTXO self-split.\n\n\
            By default (without --inspect or --dry-run), this signs, broadcasts, and spends on-chain fees \
            for an internal self-split transaction within the server's [wallet.utxo_split] policy caps. \
            Pass --inspect to read coin counts without splitting, or --dry-run to preview the split plan \
            and estimated fee without signing or broadcasting.",
        after_help = "Exit status: 0 completed, dry-run or skipped by policy, 1 RPC, manifest, config or I/O error, 2 usage error."
    )]
    UtxoPool(UtxoPool),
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
    /// Exit 1 when any unit or timer check is unhealthy (ignores sync readiness)
    #[arg(long)]
    check: bool,
    /// Exit 1 when any unit is unhealthy, a probe fails, or a service is not synced/ready
    #[arg(long, conflicts_with_all = ["prometheus", "pairing", "check"])]
    ready: bool,
    /// Default: $TENDER_STACK_STATUS_MANIFEST, else /etc/tender-stack/status.json
    #[arg(long, value_name = "PATH")]
    manifest: Option<PathBuf>,
}

#[derive(Args)]
struct UtxoPool {
    /// Inspect confirmed funding coins and split state without splitting (read-only)
    #[arg(
        long,
        conflicts_with_all = [
            "dry_run",
            "max_fee_rate_sat_per_vb",
            "max_total_fee_sats",
            "max_outputs",
            "status_file"
        ]
    )]
    inspect: bool,
    /// Preview the split plan and estimated fee without signing, broadcasting, or spending fees
    #[arg(long)]
    dry_run: bool,
    /// Tighter maximum fee rate in sat/vB, 1 to 500 (cannot exceed server policy)
    #[arg(long, value_name = "SAT_PER_VB", value_parser = clap::value_parser!(u64).range(1..=500))]
    max_fee_rate_sat_per_vb: Option<u64>,
    /// Tighter maximum total fee in satoshis, 500 to 10000000 (cannot exceed server policy)
    #[arg(long, value_name = "SATS", value_parser = clap::value_parser!(u64).range(500..=10_000_000))]
    max_total_fee_sats: Option<u64>,
    /// Tighter maximum explicit split outputs excluding change, 2 to 50 (cannot exceed server policy)
    #[arg(long, value_name = "COUNT", value_parser = clap::value_parser!(u32).range(2..=50))]
    max_outputs: Option<u32>,
    /// Optional coin size threshold in satoshis for --inspect counts
    #[arg(long, value_name = "SATS", requires = "inspect", value_parser = clap::value_parser!(u64).range(1..))]
    min_utxo_sats: Option<u64>,
    /// Print JSON output
    #[arg(long)]
    json: bool,
    /// Network to select from the status manifest when multiple ldk-server instances exist
    #[arg(
        long,
        value_name = "NETWORK",
        conflicts_with_all = ["cli_bin", "base_url", "macaroon_file", "tls_cert", "config"]
    )]
    network: Option<String>,
    /// Default: $TENDER_STACK_STATUS_MANIFEST, else /etc/tender-stack/status.json
    #[arg(
        long,
        value_name = "PATH",
        conflicts_with_all = ["cli_bin", "base_url", "macaroon_file", "tls_cert", "config"]
    )]
    manifest: Option<PathBuf>,
    /// Path to ldk-server-cli binary (bypasses status manifest)
    #[arg(long, value_name = "PATH")]
    cli_bin: Option<PathBuf>,
    /// gRPC server address as host:port without scheme (bypasses status manifest)
    #[arg(long, value_name = "HOST:PORT")]
    base_url: Option<String>,
    /// Path to macaroon file for ldk-server-cli (keeps credentials off argv)
    #[arg(long, value_name = "PATH")]
    macaroon_file: Option<PathBuf>,
    /// Path to server TLS certificate PEM file
    #[arg(long, value_name = "PATH")]
    tls_cert: Option<PathBuf>,
    /// Path to ldk-server config file for ldk-server-cli
    #[arg(long, value_name = "PATH")]
    config: Option<PathBuf>,
    /// Atomically write split outcome JSON to this path (used by systemd timer for metrics)
    #[arg(long, value_name = "PATH")]
    status_file: Option<PathBuf>,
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
    let mode = match (flags.check, flags.ready) {
        (true, false) => ExitMode::Check,
        (false, true) => ExitMode::Ready,
        (false, false) => ExitMode::Report,
        (true, true) => unreachable!("--ready conflicts with --check"),
    };
    match tender_stack_status::run_from_manifest(path.as_deref(), format, mode) {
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

fn utxo_pool(flags: UtxoPool) -> ExitCode {
    let direct = flags.cli_bin.is_some()
        || flags.base_url.is_some()
        || flags.macaroon_file.is_some()
        || flags.tls_cert.is_some()
        || flags.config.is_some();
    let target = if direct {
        UtxoPoolTarget::Direct(UtxoPoolDirectTarget {
            cli_bin: flags
                .cli_bin
                .unwrap_or_else(|| PathBuf::from("ldk-server-cli")),
            base_url: flags.base_url,
            macaroon_file: flags.macaroon_file,
            tls_cert: flags.tls_cert,
            config: flags.config,
        })
    } else {
        let path = flags
            .manifest
            .or_else(|| std::env::var_os(STATUS_MANIFEST_ENV).map(PathBuf::from))
            .unwrap_or_else(|| PathBuf::from(tender_stack_utxo_pool::DEFAULT_STATUS_MANIFEST));
        UtxoPoolTarget::Manifest {
            path,
            network: flags.network,
        }
    };
    let mode = if flags.inspect {
        UtxoPoolMode::Inspect {
            min_utxo_sats: flags.min_utxo_sats,
        }
    } else {
        UtxoPoolMode::Split {
            dry_run: flags.dry_run,
            max_fee_rate_sat_per_vb: flags.max_fee_rate_sat_per_vb,
            max_total_fee_sats: flags.max_total_fee_sats,
            max_outputs: flags.max_outputs,
            status_file: flags.status_file,
        }
    };
    let options = UtxoPoolOptions {
        target,
        mode,
        json: flags.json,
    };
    match tender_stack_utxo_pool::run(&options) {
        Ok(stdout) => emit(&format!("{stdout}\n")),
        Err(e) => {
            if flags.json {
                emit(&format!(
                    "{}\n",
                    tender_stack_utxo_pool::render_error_json(&e)
                ));
            } else {
                if let Some(outcome) = e.outcome() {
                    let _ = emit(&format!(
                        "{}\n",
                        tender_stack_utxo_pool::model::render_split_text(outcome)
                    ));
                }
                eprintln!("tender-stack utxo-pool: {e}");
            }
            ExitCode::FAILURE
        }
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
            Command::UtxoPool(flags) => utxo_pool(flags),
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
