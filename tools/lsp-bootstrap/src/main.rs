//! Spec 12: lsp-bootstrap.

use std::process::ExitCode;

use lsp_bootstrap::app;
use lsp_bootstrap::cli::{self, Command};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args_os()
        .skip(1)
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    // Read ahead of the parser, so a command line it refuses is still reported as JSON.
    let json = args.iter().any(|a| a == "--json");
    let done = match cli::parse(&args) {
        Ok(Command::Help) => app::print(cli::HELP.trim_end()).map(|()| 0),
        Ok(Command::Version) => {
            app::print(concat!("lsp-bootstrap ", env!("CARGO_PKG_VERSION"))).map(|()| 0)
        }
        Ok(Command::Run(options)) => app::run(&options),
        Err(e) => Err(e),
    };
    match done {
        Ok(code) => ExitCode::from(code),
        Err(e) => app::fail("lsp-bootstrap", &e, json),
    }
}
