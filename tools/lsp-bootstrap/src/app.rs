//! Spec 12: the effects of `lsp-bootstrap`, for each program that offers it.

use std::io::{self, Write as _};
use std::path::PathBuf;
use std::process::ExitCode;
use std::thread;
use std::time::Duration;

use crate::cli::Options;
use crate::engine::{self, Run};
use crate::error::RunError;
use crate::manifest::Manifest;
use crate::report;
use crate::runner::Host;
use crate::state::Store;

const PAUSED: u8 = 10;
pub const MANIFEST_ENV: &str = "LSP_BOOTSTRAP_MANIFEST";

/// Writes one line and flushes it, so a reader of a pipe sees it now.
pub fn print(line: &str) -> Result<(), RunError> {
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

/// Runs until ready or paused, and returns the exit status of either.
pub fn run(options: &Options) -> Result<u8, RunError> {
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

pub fn fail(program: &str, error: &RunError, json: bool) -> ExitCode {
    let reported = json && print(&report::error_json(error).to_string()).is_ok();
    if !reported {
        eprintln!("{program}: {error}");
    }
    ExitCode::from(error.kind().exit_code())
}
