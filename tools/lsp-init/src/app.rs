//! Spec 11: the effects of `lsp-init`, for each program that offers it.

use std::ffi::OsString;
use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::process::ExitCode;

use crate::cli::{self, CliError, Command, Source};
use crate::detect::Downgrade;
use crate::json::{self, Failure, Json};
use crate::model::Deployment;
use crate::next_steps::next_steps;
use crate::prompt::questionnaire;
use crate::scaffold::{TEMPLATE_DIR, Target, preflight};
use crate::validate::{validate, warnings};

/// What differs between the programs that run these effects.
pub struct Frontend {
    /// Prefix of every diagnostic.
    pub program: &'static str,
    pub version: &'static str,
    pub help: fn() -> String,
    pub usage: fn(&CliError) -> String,
}

/// Exit status of a command line that could not be read.
const USAGE: u8 = 2;

fn print(program: &str, content: &str) -> ExitCode {
    let mut out = io::stdout().lock();
    match out.write_all(content.as_bytes()).and_then(|()| out.flush()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => fail(program, format_args!("cannot write to stdout: {e}")),
    }
}

fn fail(program: &str, error: impl std::fmt::Display) -> ExitCode {
    eprintln!("{program}: {error}");
    ExitCode::FAILURE
}

fn emit(program: &str, json: &Json, code: ExitCode) -> ExitCode {
    let printed = print(program, &format!("{json}\n"));
    if printed == ExitCode::SUCCESS {
        code
    } else {
        printed
    }
}

pub fn run(frontend: &Frontend, args: Vec<OsString>) -> ExitCode {
    let program = frontend.program;
    let wants_json = cli::wants_json(&args);
    match cli::parse(args) {
        Ok(Command::Help) => print(program, &(frontend.help)()),
        Ok(Command::Version) => print(program, &format!("{program} {}\n", frontend.version)),
        Ok(Command::Skill) => print(program, cli::SKILL),
        Ok(Command::Report {
            deployment,
            target,
            downgrade,
        }) => report(program, &deployment, target, downgrade),
        Ok(Command::Write {
            source,
            target,
            downgrade,
        }) => write(program, source, target, downgrade),
        Err(e) if wants_json => {
            let json = json::usage(e.code(), e.field(), (frontend.usage)(&e));
            emit(program, &json, ExitCode::from(USAGE))
        }
        Err(e) => {
            eprintln!("{program}: {}", (frontend.usage)(&e));
            ExitCode::from(USAGE)
        }
    }
}

/// `write` for `--json`: everything it has to say goes to stdout.
fn report(
    program: &str,
    deployment: &Deployment,
    target: Target,
    downgrade: Downgrade,
) -> ExitCode {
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
        Ok(json) => emit(program, &json, ExitCode::SUCCESS),
        Err(failure) => emit(program, &failure.to_json(), ExitCode::FAILURE),
    }
}

fn write(program: &str, source: Source, target: Target, downgrade: Downgrade) -> ExitCode {
    if source == Source::Questions && !io::stdin().is_terminal() {
        eprintln!("{program}: standard input is not a terminal: pass --non-interactive");
        return ExitCode::from(USAGE);
    }
    if let Source::Flags(deployment) = &source {
        let errors = validate(deployment);
        if !errors.is_empty() {
            for e in errors {
                eprintln!("{program}: {e}");
            }
            return ExitCode::FAILURE;
        }
    }
    let destination = target.clone();
    let plan = match preflight(target, Path::new(TEMPLATE_DIR)) {
        Ok(plan) => plan,
        Err(e) => return fail(program, e),
    };
    let (deployment, downgrade) = match source {
        Source::Flags(deployment) => {
            for w in warnings(&deployment) {
                eprintln!("{program}: warning: {w}");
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
                Err(e) => return fail(program, e),
            }
        }
    };
    match plan.write(&deployment, downgrade) {
        Ok(report) => {
            eprint!("{}", next_steps(&destination, &deployment, &report));
            ExitCode::SUCCESS
        }
        Err(e) => fail(program, e),
    }
}
