//! Spec 10: the services' unit health and a few facts from each, read-only.

pub mod manifest;
pub mod probe;
pub mod verdict;

use std::path::Path;

use manifest::{Manifest, ManifestError};

pub const DEFAULT_MANIFEST: &str = "/etc/lsp/status.json";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    pub stdout: String,
    pub exit_code: u8,
}

/// Reads the manifest, asks the host, and renders. `check` makes an unhealthy report exit 1.
pub fn run_from_manifest(
    path: Option<&Path>,
    json: bool,
    check: bool,
) -> Result<Run, ManifestError> {
    let manifest = Manifest::load(path.unwrap_or(Path::new(DEFAULT_MANIFEST)))?;
    let report = probe::collect(&manifest);
    let stdout = if json {
        verdict::render_json(&report)
    } else {
        verdict::table(&report)
    };
    Ok(Run {
        stdout,
        exit_code: u8::from(check && !report.healthy()),
    })
}
