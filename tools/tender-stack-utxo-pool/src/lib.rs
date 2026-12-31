//! Spec: specs/deployment-and-bootstrap.md: `tender-stack utxo-pool`, inspecting and splitting LSPS2 funding coins.

pub mod exec;
pub mod model;

use std::fmt;
use std::io;
use std::path::PathBuf;

pub use model::render_error_json;
use model::{
    FundingCoins, SplitOutcome, build_cli_args, parse_funding_coins, parse_split_outcome,
    render_inspect_json, render_inspect_text, render_split_json, render_split_text,
    resolve_manifest_cli, status_file_json, validate_base_url,
};

pub const DEFAULT_STATUS_MANIFEST: &str = "/etc/tender-stack/status.json";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirectTarget {
    pub cli_bin: PathBuf,
    pub base_url: Option<String>,
    pub macaroon_file: Option<PathBuf>,
    pub tls_cert: Option<PathBuf>,
    pub config: Option<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Manifest {
        path: PathBuf,
        network: Option<String>,
    },
    Direct(DirectTarget),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Mode {
    Inspect {
        min_utxo_sats: Option<u64>,
    },
    Split {
        dry_run: bool,
        max_fee_rate_sat_per_vb: Option<u64>,
        max_total_fee_sats: Option<u64>,
        max_outputs: Option<u32>,
        status_file: Option<PathBuf>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Options {
    pub target: Target,
    pub mode: Mode,
    pub json: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Error {
    ManifestRead {
        path: PathBuf,
        kind: io::ErrorKind,
        cause: String,
    },
    ManifestInvalid {
        path: PathBuf,
        detail: String,
    },
    NoLdkServer {
        path: PathBuf,
    },
    AmbiguousNetwork {
        path: PathBuf,
        networks: Vec<String>,
    },
    UnknownNetwork {
        path: PathBuf,
        requested: String,
        available: Vec<String>,
    },
    InvalidBaseUrl {
        detail: &'static str,
    },
    CliSpawn {
        cli: PathBuf,
        cause: String,
    },
    CliIo {
        cli: PathBuf,
        cause: String,
        may_have_broadcast: bool,
    },
    CliTimedOut {
        cli: PathBuf,
        timeout_secs: u64,
        may_have_broadcast: bool,
    },
    CliExit {
        cli: PathBuf,
        code: i32,
        stderr: String,
        may_have_broadcast: bool,
    },
    CliNotUtf8 {
        cli: PathBuf,
        may_have_broadcast: bool,
    },
    CliBadJson {
        cli: PathBuf,
        detail: String,
        may_have_broadcast: bool,
    },
    StatusFileIo {
        operation: &'static str,
        path: PathBuf,
        cause: String,
        outcome: Option<Box<SplitOutcome>>,
    },
}

impl Error {
    pub fn kind_code(&self) -> &'static str {
        match self {
            Self::ManifestRead { .. }
            | Self::ManifestInvalid { .. }
            | Self::NoLdkServer { .. }
            | Self::AmbiguousNetwork { .. }
            | Self::UnknownNetwork { .. } => "manifest",
            Self::InvalidBaseUrl { .. } => "config",
            Self::CliSpawn { .. }
            | Self::CliIo { .. }
            | Self::CliTimedOut { .. }
            | Self::CliExit { .. }
            | Self::CliNotUtf8 { .. }
            | Self::CliBadJson { .. } => "rpc",
            Self::StatusFileIo { .. } => "status_file",
        }
    }

    pub fn outcome(&self) -> Option<&SplitOutcome> {
        match self {
            Self::StatusFileIo { outcome, .. } => outcome.as_deref(),
            _ => None,
        }
    }

    pub fn may_have_broadcast(&self) -> bool {
        match self {
            Self::CliIo {
                may_have_broadcast, ..
            }
            | Self::CliTimedOut {
                may_have_broadcast, ..
            }
            | Self::CliExit {
                may_have_broadcast, ..
            }
            | Self::CliNotUtf8 {
                may_have_broadcast, ..
            }
            | Self::CliBadJson {
                may_have_broadcast, ..
            } => *may_have_broadcast,
            Self::StatusFileIo { outcome, .. } => {
                matches!(outcome.as_deref(), Some(SplitOutcome::Broadcast { .. }))
            }
            Self::ManifestRead { .. }
            | Self::ManifestInvalid { .. }
            | Self::NoLdkServer { .. }
            | Self::AmbiguousNetwork { .. }
            | Self::UnknownNetwork { .. }
            | Self::InvalidBaseUrl { .. }
            | Self::CliSpawn { .. } => false,
        }
    }
}

const BROADCAST_UNCERTAIN: &str = "; the split transaction may still have broadcast; run 'tender-stack utxo-pool --inspect' (with the same connection flags) to check";

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ManifestRead {
                path,
                kind: io::ErrorKind::NotFound,
                cause,
            } => write!(
                f,
                "cannot read the manifest {}: {cause}: set services.tender-stack.status.enable = true on this host, or pass --cli-bin <PATH> with --config <PATH> (or with --base-url, --macaroon-file, and --tls-cert)",
                path.display()
            ),
            Self::ManifestRead { path, cause, .. } => {
                write!(f, "cannot read the manifest {}: {cause}", path.display())
            }
            Self::ManifestInvalid { path, detail } => {
                write!(f, "cannot use the manifest {}: {detail}", path.display())
            }
            Self::NoLdkServer { path } => write!(
                f,
                "no ldk-server daemon is listed in {}: enable services.tender-stack.ldk-server.<network>, or pass --cli-bin <PATH> with --config <PATH> (or with --base-url, --macaroon-file, and --tls-cert)",
                path.display()
            ),
            Self::AmbiguousNetwork { path, networks } => write!(
                f,
                "multiple ldk-server networks in {} ({}): pass --network <network>",
                path.display(),
                networks.join(", ")
            ),
            Self::UnknownNetwork {
                path,
                requested,
                available,
            } => write!(
                f,
                "ldk-server network {requested:?} is not listed in {} (available: {})",
                path.display(),
                available.join(", ")
            ),
            Self::InvalidBaseUrl { detail } => f.write_str(detail),
            Self::CliSpawn { cli, cause } => {
                if cli == std::path::Path::new("ldk-server-cli") {
                    write!(
                        f,
                        "{}: {cause}: pass --cli-bin /run/current-system/sw/bin/ldk-server-cli-<network> or omit direct flags to use the status manifest",
                        cli.display()
                    )
                } else {
                    write!(f, "{}: {cause}", cli.display())
                }
            }
            Self::CliIo {
                cli,
                cause,
                may_have_broadcast,
            } => {
                let tail = if *may_have_broadcast {
                    BROADCAST_UNCERTAIN
                } else {
                    ""
                };
                write!(f, "{}: {cause}{tail}", cli.display())
            }
            Self::CliTimedOut {
                cli,
                timeout_secs,
                may_have_broadcast,
            } => {
                let tail = if *may_have_broadcast {
                    BROADCAST_UNCERTAIN
                } else {
                    ""
                };
                write!(f, "{}: no answer in {timeout_secs} s{tail}", cli.display())
            }
            Self::CliExit {
                cli,
                code,
                stderr,
                may_have_broadcast,
            } => {
                if stderr.contains("[wallet.utxo_split].enabled = false") {
                    write!(
                        f,
                        "{}: exit {code}: {stderr}: enable [utxo_pool] in tender-stack.toml or services.tender-stack.ldk-server.<network>.utxoPool.enable = true and rebuild",
                        cli.display()
                    )
                } else if *may_have_broadcast {
                    write!(
                        f,
                        "{}: exit {code}: {stderr}{BROADCAST_UNCERTAIN}",
                        cli.display()
                    )
                } else {
                    write!(f, "{}: exit {code}: {stderr}", cli.display())
                }
            }
            Self::CliNotUtf8 {
                cli,
                may_have_broadcast,
            } => {
                let tail = if *may_have_broadcast {
                    BROADCAST_UNCERTAIN
                } else {
                    ""
                };
                write!(f, "{}: output is not UTF-8{tail}", cli.display())
            }
            Self::CliBadJson {
                cli,
                detail,
                may_have_broadcast,
            } => {
                let tail = if *may_have_broadcast {
                    BROADCAST_UNCERTAIN
                } else {
                    ""
                };
                write!(
                    f,
                    "{}: unexpected JSON output: {detail}{tail}",
                    cli.display()
                )
            }
            Self::StatusFileIo {
                operation,
                path,
                cause,
                ..
            } => write!(
                f,
                "cannot {operation} status file {}: {cause}",
                path.display()
            ),
        }
    }
}

impl std::error::Error for Error {}

pub fn run(options: &Options) -> Result<String, Error> {
    let resolved = match &options.target {
        Target::Manifest { path, network } => {
            let text = std::fs::read_to_string(path).map_err(|e| Error::ManifestRead {
                path: path.clone(),
                kind: e.kind(),
                cause: e.to_string(),
            })?;
            let (_, cli_bin) = resolve_manifest_cli(path, &text, network.as_deref())?;
            DirectTarget {
                cli_bin,
                base_url: None,
                macaroon_file: None,
                tls_cert: None,
                config: None,
            }
        }
        Target::Direct(direct) => {
            if let Some(url) = &direct.base_url {
                validate_base_url(url)?;
            }
            direct.clone()
        }
    };

    if let Mode::Split {
        status_file: Some(path),
        ..
    } = &options.mode
    {
        exec::precheck_status_file(path)?;
    }

    let may_have_broadcast = matches!(options.mode, Mode::Split { dry_run: false, .. });
    let (cli_bin, args) = build_cli_args(&resolved, &options.mode);
    let reply = exec::run_json(&cli_bin, &args, may_have_broadcast)?;

    match &options.mode {
        Mode::Inspect { .. } => {
            let coins: FundingCoins =
                parse_funding_coins(&reply).map_err(|detail| Error::CliBadJson {
                    cli: cli_bin.clone(),
                    detail,
                    may_have_broadcast: false,
                })?;
            Ok(if options.json {
                render_inspect_json(&coins)
            } else {
                render_inspect_text(&coins)
            })
        }
        Mode::Split { status_file, .. } => {
            let outcome: SplitOutcome =
                parse_split_outcome(&reply).map_err(|detail| Error::CliBadJson {
                    cli: cli_bin.clone(),
                    detail,
                    may_have_broadcast,
                })?;
            if let Some(path) = status_file {
                let record = status_file_json(&outcome, exec::unix_now());
                if let Err(mut err) = exec::write_status_file(path, &record) {
                    if let Error::StatusFileIo {
                        outcome: ref mut slot,
                        ..
                    } = err
                    {
                        *slot = Some(Box::new(outcome));
                    }
                    return Err(err);
                }
            }
            Ok(if options.json {
                render_split_json(&outcome)
            } else {
                render_split_text(&outcome)
            })
        }
    }
}
