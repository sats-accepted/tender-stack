//! Spec 11: the effects of `lsp-init`.

use std::ffi::OsString;
use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::process::ExitCode;

use lsp_init::cli::{self, Command, Source};
use lsp_init::detect::Downgrade;
use lsp_init::json::{self, Failure, Json};
use lsp_init::model::Deployment;
use lsp_init::next_steps::next_steps;
use lsp_init::prompt::questionnaire;
use lsp_init::scaffold::{TEMPLATE_DIR, Target, preflight};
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

fn emit(json: &Json, code: ExitCode) -> ExitCode {
    let printed = print(&format!("{json}\n"));
    if printed == ExitCode::SUCCESS {
        code
    } else {
        printed
    }
}

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let wants_json = cli::wants_json(&args);
    match cli::parse(args) {
        Ok(Command::Help) => print(cli::HELP),
        Ok(Command::Version) => print(concat!("lsp-init ", env!("CARGO_PKG_VERSION"), "\n")),
        Ok(Command::Skill) => print(cli::SKILL),
        Ok(Command::Report {
            deployment,
            target,
            downgrade,
        }) => report(&deployment, target, downgrade),
        Ok(Command::Write {
            source,
            target,
            downgrade,
        }) => write(source, target, downgrade),
        Err(e) if wants_json => emit(&Failure::Usage(e).to_json(), ExitCode::from(USAGE)),
        Err(e) => {
            eprintln!("lsp-init: {e}");
            ExitCode::from(USAGE)
        }
    }
}

/// `write` for `--json`: everything it has to say goes to stdout.
fn report(deployment: &Deployment, target: Target, downgrade: Downgrade) -> ExitCode {
    let written = || {
        let errors = validate(deployment);
        if !errors.is_empty() {
            return Err(Failure::Validation(errors));
        }
        let destination = target.clone();
        let report = preflight(target, Path::new(TEMPLATE_DIR))
            .and_then(|plan| plan.write(deployment, downgrade))
            .map_err(Failure::Scaffold)?;
        Ok(json::success(
            &destination,
            deployment,
            &report,
            &warnings(deployment),
        ))
    };
    match written() {
        Ok(json) => emit(&json, ExitCode::SUCCESS),
        Err(failure) => emit(&failure.to_json(), ExitCode::FAILURE),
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
    let destination = target.clone();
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
            eprint!("{}", next_steps(&destination, &deployment, &report));
            ExitCode::SUCCESS
        }
        Err(e) => fail(e),
    }
}
