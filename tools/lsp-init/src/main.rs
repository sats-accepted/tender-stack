//! Spec 11: the effects of `lsp-init`.

use std::fmt;
use std::fs::OpenOptions;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use lsp_init::cli::{self, Command, Output};
use lsp_init::render::render;
use lsp_init::validate::{validate, warnings};

/// Exit status of a command line that could not be read.
const USAGE: u8 = 2;

enum OutputError {
    Exists { path: PathBuf },
    Create { path: PathBuf, source: io::Error },
    Write { path: PathBuf, source: io::Error },
    Stdout { source: io::Error },
}

impl fmt::Display for OutputError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Exists { path } => write!(f, "refusing to overwrite {}", path.display()),
            Self::Create { path, source } => {
                write!(f, "cannot create {}: {source}", path.display())
            }
            Self::Write { path, source } => write!(f, "cannot write {}: {source}", path.display()),
            Self::Stdout { source } => write!(f, "cannot write to stdout: {source}"),
        }
    }
}

fn write_new(path: &Path, content: &str) -> Result<(), OutputError> {
    let path_buf = || path.to_path_buf();
    // create_new refuses a symlink as well as a file.
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
        .map_err(|source| match source.kind() {
            io::ErrorKind::AlreadyExists => OutputError::Exists { path: path_buf() },
            _ => OutputError::Create {
                path: path_buf(),
                source,
            },
        })?;
    file.write_all(content.as_bytes())
        .and_then(|()| file.sync_all())
        .map_err(|source| OutputError::Write {
            path: path_buf(),
            source,
        })
}

fn write_stdout(content: &str) -> Result<(), OutputError> {
    let mut out = io::stdout().lock();
    out.write_all(content.as_bytes())
        .and_then(|()| out.flush())
        .map_err(|source| OutputError::Stdout { source })
}

fn main() -> ExitCode {
    let command = match cli::parse(std::env::args_os().skip(1)) {
        Ok(command) => command,
        Err(e) => {
            eprintln!("lsp-init: {e}");
            return ExitCode::from(USAGE);
        }
    };
    let written = match command {
        Command::Help => write_stdout(cli::HELP),
        Command::Version => write_stdout(concat!("lsp-init ", env!("CARGO_PKG_VERSION"), "\n")),
        Command::Generate { deployment, output } => {
            let errors = validate(&deployment);
            if !errors.is_empty() {
                for e in errors {
                    eprintln!("lsp-init: {e}");
                }
                return ExitCode::FAILURE;
            }
            for w in warnings(&deployment) {
                eprintln!("lsp-init: warning: {w}");
            }
            let toml = render(&deployment);
            match output {
                Output::Stdout => write_stdout(&toml),
                Output::File(path) => write_new(&path, &toml),
            }
        }
    };
    match written {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("lsp-init: {e}");
            ExitCode::FAILURE
        }
    }
}
