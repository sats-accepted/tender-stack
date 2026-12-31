//! Spec: specs/deployment-and-bootstrap.md: the services' unit health and a few facts from each, read-only.

pub mod manifest;
pub mod pairing;
pub mod probe;
pub mod prometheus;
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

/// Reads the manifest, asks the host, and renders. `check` makes an unhealthy report exit 1.
pub fn run_from_manifest(
    path: Option<&Path>,
    format: OutputFormat,
    check: bool,
) -> Result<Run, ManifestError> {
    let manifest = Manifest::load(path.unwrap_or(Path::new(DEFAULT_MANIFEST)))?;
    let report = probe::collect(&manifest);
    let stdout = match format {
        OutputFormat::Table => verdict::table(&report),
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
    Ok(Run {
        stdout,
        exit_code: u8::from(check && !report.healthy()),
    })
}
