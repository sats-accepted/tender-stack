//! Spec: specs/deployment-and-bootstrap.md: the services' unit health and a few facts from each, read-only.

pub mod manifest;
pub mod pairing;
pub mod probe;
pub mod prometheus;
pub mod routes;
pub mod verdict;

use std::path::Path;

use manifest::{Manifest, ManifestError};

pub const DEFAULT_MANIFEST: &str = "/etc/tender-stack/status.json";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    pub stdout: String,
    pub exit_code: u8,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputFormat {
    Table,
    Json,
    Prometheus,
    Pairing,
    PairingJson,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExitMode {
    /// Always exit 0 after printing the report.
    Report,
    /// Exit 1 when any unit or timer check is unhealthy.
    Check,
    /// Exit 1 when any unit or check is unhealthy, any probe fails, or any service is not ready.
    Ready,
}

/// Reads the manifest, asks the host, and renders according to `format` and `mode`.
pub fn run_from_manifest(
    path: Option<&Path>,
    format: OutputFormat,
    mode: ExitMode,
) -> Result<Run, ManifestError> {
    let manifest = Manifest::load(path.unwrap_or(Path::new(DEFAULT_MANIFEST)))?;
    let report = probe::collect(&manifest);
    let stdout = match format {
        OutputFormat::Table => match mode {
            ExitMode::Ready => verdict::table_ready(&report),
            ExitMode::Report | ExitMode::Check => verdict::table(&report),
        },
        OutputFormat::Json => verdict::render_json(&report),
        OutputFormat::Prometheus => prometheus::render(&report, probe::unix_now()),
        OutputFormat::Pairing => {
            pairing::render_text(&pairing::resolve(&manifest.pairing, &report))
        }
        OutputFormat::PairingJson => pairing::render_json(
            &pairing::resolve(&manifest.pairing, &report),
            report.healthy(),
        ),
    };
    let exit_code = match mode {
        ExitMode::Report => 0,
        ExitMode::Check => u8::from(!report.healthy()),
        ExitMode::Ready => u8::from(!report.ready()),
    };
    Ok(Run { stdout, exit_code })
}
