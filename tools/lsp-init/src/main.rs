//! Spec 11: `lsp-init`.

use std::process::ExitCode;

use lsp_init::app::{self, Frontend};
use lsp_init::cli;

fn main() -> ExitCode {
    let frontend = Frontend {
        program: "lsp-init",
        version: env!("CARGO_PKG_VERSION"),
        help: || cli::HELP.to_owned(),
        usage: ToString::to_string,
    };
    app::run(&frontend, std::env::args_os().skip(1).collect())
}
