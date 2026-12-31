//! Spec: specs/deployment-and-bootstrap.md: command line errors that never repeat what was typed.

use std::ffi::OsString;
use std::io::Write as _;
use std::process::ExitCode;

use clap::error::{ContextKind, ContextValue, ErrorKind};
use tender_stack_bootstrap::error::RunError;
use tender_stack_core::json::Json;
use tender_stack_init::cli::CliError;

const EXIT_USAGE: u8 = 2;

#[derive(Debug, PartialEq, Eq)]
pub struct Refusal {
    pub code: &'static str,
    pub flag: Option<String>,
    pub message: String,
}

/// The long flag a clap context entry starts with, cut before anything that could be a value.
fn flag_name(text: &str) -> Option<String> {
    let body = text.strip_prefix("--")?;
    let end = body
        .find(|c: char| !(c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'))
        .unwrap_or(body.len());
    (end > 0).then(|| format!("--{}", &body[..end]))
}

/// Reads flag names alone from the context, never a value or a subcommand.
fn flag(error: &clap::Error, key: ContextKind) -> Option<String> {
    match error.get(key) {
        Some(ContextValue::String(s)) => flag_name(s),
        Some(ContextValue::Strings(all)) => all.iter().find_map(|s| flag_name(s)),
        _ => None,
    }
}

/// Whether `name` was typed as a flag: after `--`, a word shaped like one is a value.
fn typed_as_flag(name: &str, args: &[OsString]) -> bool {
    args.iter()
        .take_while(|a| *a != "--")
        .any(|a| a.to_str().and_then(flag_name).as_deref() == Some(name))
}

pub fn describe(error: &clap::Error, args: &[OsString]) -> Refusal {
    let flag_at_fault = flag(error, ContextKind::InvalidArg)
        .filter(|f| error.kind() != ErrorKind::UnknownArgument || typed_as_flag(f, args));
    let named = flag_at_fault.as_deref().unwrap_or("an argument");
    let (code, message) = match error.kind() {
        ErrorKind::UnknownArgument => (
            "unknown_argument",
            flag_at_fault.as_ref().map_or_else(
                || "unexpected argument".to_owned(),
                |f| format!("unknown argument {f}"),
            ),
        ),
        ErrorKind::InvalidSubcommand => ("unknown_subcommand", "unknown subcommand".to_owned()),
        ErrorKind::MissingSubcommand | ErrorKind::DisplayHelpOnMissingArgumentOrSubcommand => (
            "missing_subcommand",
            "name a subcommand: init, bootstrap, status, utxo-pool or skill".to_owned(),
        ),
        ErrorKind::InvalidValue | ErrorKind::ValueValidation => {
            ("bad_value", format!("missing or invalid value for {named}"))
        }
        ErrorKind::TooManyValues => ("unexpected_value", format!("{named} takes no value")),
        ErrorKind::ArgumentConflict => match flag(error, ContextKind::PriorArg) {
            Some(prior) if Some(&prior) != flag_at_fault.as_ref() => (
                "conflicting_flags",
                format!("{named} conflicts with {prior}"),
            ),
            _ => ("repeated_flag", format!("{named} is given twice")),
        },
        ErrorKind::MissingRequiredArgument => ("missing_flag", format!("{named} is required")),
        ErrorKind::InvalidUtf8 => ("non_utf8_argument", "an argument is not UTF-8".to_owned()),
        _ => ("usage", "cannot read the command line".to_owned()),
    };
    Refusal {
        code,
        flag: flag_at_fault,
        message,
    }
}

pub fn failure(kind: &'static str, message: &str) -> Json {
    let text = |s: &str| Json::String(s.to_owned());
    Json::Object(vec![
        ("ok", Json::Bool(false)),
        ("error_kind", text(kind)),
        (
            "errors",
            Json::Array(vec![Json::Object(vec![
                ("code", text(kind)),
                ("message", text(message)),
            ])]),
        ),
    ])
}

/// Reports a refused command line, as JSON when `--json` was asked for.
pub fn refuse(error: &clap::Error, args: &[OsString]) -> ExitCode {
    let refusal = describe(error, args);
    let wants_json = tender_stack_init::cli::wants_json(args);
    // `tender-stack bootstrap` keeps the error object of specs/deployment-and-bootstrap.md.
    let bootstrap = args.first().is_some_and(|a| a == "bootstrap");
    let report = || {
        if bootstrap {
            tender_stack_bootstrap::report::error_json(&RunError::Usage {
                code: refusal.code,
                message: refusal.message.clone(),
            })
        } else {
            tender_stack_init::json::usage(
                refusal.code,
                refusal.flag.as_deref(),
                refusal.message.clone(),
            )
        }
    };
    if !(wants_json && writeln!(std::io::stdout(), "{}", report()).is_ok()) {
        eprintln!(
            "tender-stack: {}. See `tender-stack --help`",
            refusal.message
        );
    }
    ExitCode::from(EXIT_USAGE)
}

/// tender-stack-init's message, without the value it quotes.
pub fn init(error: &CliError) -> String {
    match error {
        CliError::InvalidValue { flag, expected, .. } => format!("{flag} takes {expected}"),
        CliError::InvalidPeer { .. } => {
            "--peer takes <uri>,<capacity_sats>[,announce=<bool>][,min=<sats>]".to_owned()
        }
        other => other.to_string(),
    }
}
