//! Spec: specs/deployment-and-bootstrap.md: what a command line asks of a run.

use std::path::PathBuf;

use crate::engine::Startup;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Options {
    /// Seconds between passes, with `--watch`.
    pub watch: Option<u64>,
    pub fee_buffer_sats: u64,
    pub startup: Startup,
    pub json: bool,
    pub manifest: PathBuf,
    pub state_dir: Option<PathBuf>,
}

pub const DEFAULT_INTERVAL: u64 = 15;
pub const DEFAULT_FEE_BUFFER: u64 = 2000;
pub const MAX_INTERVAL: u64 = 3600;
pub const MAX_FEE_BUFFER: u64 = 10_000_000;
