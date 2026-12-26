//! Spec 11: the effects of `lsp-init`.

use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::process::ExitCode;

use lsp_init::cli::{self, Command, Source};
use lsp_init::detect::Downgrade;
use lsp_init::prompt::questionnaire;
use lsp_init::scaffold::{Report, TEMPLATE_DIR, Target, preflight};
use lsp_init::validate::{validate, warnings};

/// Exit status of a command line that could not be read.
const USAGE: u8 = 2;

fn print(content: &str) -> ExitCode {
    let mut out = io::stdout().lock();
    match out.write_all(content.as_bytes()).and_then(|()| out.flush()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => fail(format_args!("cannot write to stdout: {e}")),
    }
}

fn fail(error: impl std::fmt::Display) -> ExitCode {
    eprintln!("lsp-init: {error}");
    ExitCode::FAILURE
}

fn main() -> ExitCode {
    match cli::parse(std::env::args_os().skip(1)) {
        Ok(Command::Help) => print(cli::HELP),
        Ok(Command::Version) => print(concat!("lsp-init ", env!("CARGO_PKG_VERSION"), "\n")),
        Ok(Command::Write {
            source,
            target,
            downgrade,
        }) => write(source, target, downgrade),
        Err(e) => {
            eprintln!("lsp-init: {e}");
            ExitCode::from(USAGE)
        }
    }
}

fn write(source: Source, target: Target, downgrade: Downgrade) -> ExitCode {
    if source == Source::Questions && !io::stdin().is_terminal() {
        eprintln!("lsp-init: standard input is not a terminal: pass --non-interactive");
        return ExitCode::from(USAGE);
    }
    if let Source::Flags(deployment) = &source {
        let errors = validate(deployment);
        if !errors.is_empty() {
            for e in errors {
                eprintln!("lsp-init: {e}");
            }
            return ExitCode::FAILURE;
        }
    }
    let directory = match &target {
        Target::Repository { dir, .. } => Some(dir.clone()),
        Target::Stdout | Target::File { .. } => None,
    };
    let plan = match preflight(target, Path::new(TEMPLATE_DIR)) {
        Ok(plan) => plan,
        Err(e) => return fail(e),
    };
    let (deployment, downgrade) = match source {
        Source::Flags(deployment) => {
            for w in warnings(&deployment) {
                eprintln!("lsp-init: warning: {w}");
            }
            (*deployment, downgrade)
        }
        Source::Questions => {
            let answers = questionnaire(
                io::stdin().lock(),
                io::stderr().lock(),
                plan.existing(),
                downgrade,
            );
            match answers {
                Ok(answers) => answers,
                Err(e) => return fail(e),
            }
        }
    };
    match plan.write(&deployment, downgrade) {
        Ok(report) => {
            if let Some(dir) = directory {
                notice(&dir, &report);
            }
            ExitCode::SUCCESS
        }
        Err(e) => fail(e),
    }
}

/// A word of a shell command.
fn quoted(word: &str) -> String {
    let plain = |c: char| c.is_ascii_alphanumeric() || "/._-".contains(c);
    if !word.is_empty() && word.chars().all(plain) {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', r"'\''"))
    }
}

fn notice(dir: &Path, report: &Report) {
    if report.kept_untracked.is_empty() {
        return;
    }
    let files: Vec<String> = report.kept_untracked.iter().map(|f| quoted(f)).collect();
    eprintln!(
        "lsp-init: kept files that git does not track, which the flake cannot see. Add them with:\n  git -C {} add -f -- {}",
        quoted(&dir.display().to_string()),
        files.join(" ")
    );
}
