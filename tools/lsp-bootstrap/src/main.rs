//! Spec 12: lsp-bootstrap.

use std::io::{self, Write as _};
use std::path::PathBuf;
use std::process::ExitCode;
use std::thread;
use std::time::Duration;

use lsp_bootstrap::cli::{self, Command, Options};
use lsp_bootstrap::engine::{self, Run};
use lsp_bootstrap::error::RunError;
use lsp_bootstrap::manifest::Manifest;
use lsp_bootstrap::report;
use lsp_bootstrap::runner::Host;
use lsp_bootstrap::state::Store;

const PAUSED: u8 = 10;
const MANIFEST_ENV: &str = "LSP_BOOTSTRAP_MANIFEST";

/// Writes one line and flushes it, so a reader of a pipe sees it now.
fn print(line: &str) -> Result<(), RunError> {
    let mut out = io::stdout().lock();
    writeln!(out, "{line}")
        .and_then(|()| out.flush())
        .map_err(|e| RunError::StateIo {
            operation: "write",
            path: "stdout".into(),
            cause: e.to_string(),
        })
}

fn manifest(options: &Options) -> Result<Manifest, RunError> {
    let path = options
        .manifest
        .clone()
        .or_else(|| std::env::var_os(MANIFEST_ENV).map(PathBuf::from))
        .ok_or_else(|| RunError::Usage {
            code: "no_manifest",
            message: format!("no manifest: pass --manifest or set {MANIFEST_ENV}"),
        })?;
    let text = std::fs::read_to_string(&path).map_err(|e| RunError::Manifest {
        path: path.clone(),
        detail: e.to_string(),
    })?;
    Manifest::parse(&text).map_err(|detail| RunError::Manifest { path, detail })
}

fn bootstrap(options: &Options) -> Result<u8, RunError> {
    let manifest = manifest(options)?;
    let store = Store::open(options.state_dir.as_ref().unwrap_or(&manifest.state_dir))?;
    let mut state = store.load()?;
    let mut host = Host {
        manifest: &manifest,
        store,
    };
    engine::start(&manifest, &options.startup, &mut state, &mut host)?;
    let mut run = Run::new(options.watch.is_some(), options.fee_buffer_sats);
    let mut printed = None;
    loop {
        let report = engine::tick(&manifest, &mut run, &mut state, &mut host)?;
        let transition = report::transition(&report);
        if printed.as_ref() != Some(&transition) {
            print(&if options.json {
                report::json(&manifest, &report).to_string()
            } else {
                report::human(&manifest, &report)
            })?;
            printed = Some(transition);
        }
        let Some(pause) = &report.pause else {
            return Ok(0);
        };
        match options.watch {
            Some(interval) if pause.polls() => thread::sleep(Duration::from_secs(interval)),
            _ => return Ok(PAUSED),
        }
    }
}

fn fail(error: &RunError, json: bool) -> ExitCode {
    let reported = json && print(&report::error_json(error).to_string()).is_ok();
    if !reported {
        eprintln!("lsp-bootstrap: {error}");
    }
    ExitCode::from(error.kind().exit_code())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    // Read ahead of the parser, so a command line it refuses is still reported as JSON.
    let json = args.iter().any(|a| a == "--json");
    let done = match cli::parse(&args) {
        Ok(Command::Help) => print(cli::HELP.trim_end()).map(|()| 0),
        Ok(Command::Version) => {
            print(concat!("lsp-bootstrap ", env!("CARGO_PKG_VERSION"))).map(|()| 0)
        }
        Ok(Command::Run(options)) => bootstrap(&options),
        Err(e) => Err(e),
    };
    match done {
        Ok(code) => ExitCode::from(code),
        Err(e) => fail(&e, json),
    }
}
