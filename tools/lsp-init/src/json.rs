//! Spec 11: what `lsp-init --json` prints.

use std::fmt::{self, Write as _};

use crate::cli::CliError;
use crate::model::Deployment;
use crate::next_steps::steps;
use crate::scaffold::{Report, ScaffoldError, Target};
use crate::validate::{ValidationError, Warning};

/// The JSON this crate emits, which has no numbers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Json {
    Null,
    Bool(bool),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(&'static str, Json)>),
}

fn string(out: &mut fmt::Formatter<'_>, text: &str) -> fmt::Result {
    out.write_char('"')?;
    for c in text.chars() {
        match c {
            '"' => out.write_str("\\\"")?,
            '\\' => out.write_str("\\\\")?,
            '\n' => out.write_str("\\n")?,
            '\r' => out.write_str("\\r")?,
            '\t' => out.write_str("\\t")?,
            // RFC 8259 section 7: U+0000 to U+001F must be escaped.
            c if c <= '\u{1f}' => write!(out, "\\u{:04x}", u32::from(c))?,
            c => out.write_char(c)?,
        }
    }
    out.write_char('"')
}

impl fmt::Display for Json {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Null => f.write_str("null"),
            Self::Bool(b) => write!(f, "{b}"),
            Self::String(s) => string(f, s),
            Self::Array(items) => {
                f.write_char('[')?;
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        f.write_char(',')?;
                    }
                    item.fmt(f)?;
                }
                f.write_char(']')
            }
            Self::Object(members) => {
                f.write_char('{')?;
                for (i, (key, value)) in members.iter().enumerate() {
                    if i > 0 {
                        f.write_char(',')?;
                    }
                    string(f, key)?;
                    f.write_char(':')?;
                    value.fmt(f)?;
                }
                f.write_char('}')
            }
        }
    }
}

fn text(value: impl ToString) -> Json {
    Json::String(value.to_string())
}

fn texts<T: ToString>(values: impl IntoIterator<Item = T>) -> Json {
    Json::Array(values.into_iter().map(text).collect())
}

fn coded(code: &'static str, message: impl ToString) -> [(&'static str, Json); 2] {
    [("code", text(code)), ("message", text(message))]
}

pub fn success(
    target: &Target,
    deployment: &Deployment,
    report: &Report,
    warnings: &[Warning],
) -> Json {
    let (mode, path, written) = match target {
        Target::Repository { dir, .. } => (
            "scaffold",
            dir.display().to_string(),
            report.written.clone(),
        ),
        Target::File { path, .. } => {
            let path = path.display().to_string();
            ("toml-only", path.clone(), vec![path])
        }
        // The command line refuses `--json` with stdout.
        Target::Stdout => ("toml-only", "-".to_owned(), Vec::new()),
    };
    let warnings = warnings
        .iter()
        .map(|w| Json::Object(coded(w.code(), w).into()))
        .collect();
    Json::Object(vec![
        ("ok", Json::Bool(true)),
        ("mode", text(mode)),
        ("profile", text(deployment.profile.kind())),
        ("network", text(deployment.network)),
        ("path", Json::String(path)),
        ("files_written", texts(written)),
        ("files_kept", texts(&report.kept)),
        ("untracked_kept", texts(&report.kept_untracked)),
        ("git_initialized", Json::Bool(report.git_initialized)),
        ("warnings", Json::Array(warnings)),
        (
            "secret_paths",
            texts(deployment.secret_paths().into_iter().map(|(_, path)| path)),
        ),
        ("next_steps", texts(steps(target, deployment, report))),
    ])
}

/// Why nothing, or not everything, was written.
#[derive(Debug)]
pub enum Failure {
    Usage(CliError),
    Validation(Vec<ValidationError>),
    Scaffold(ScaffoldError),
}

impl Failure {
    pub fn to_json(&self) -> Json {
        let error = |code, field: Option<String>, message: String| {
            let [code, message] = coded(code, message);
            Json::Object(vec![
                code,
                ("field", field.map_or(Json::Null, Json::String)),
                message,
            ])
        };
        let (kind, errors) = match self {
            Self::Usage(e) => (
                "usage",
                vec![error(e.code(), e.field().map(str::to_owned), e.to_string())],
            ),
            Self::Validation(errors) => (
                "validation",
                errors
                    .iter()
                    .map(|e| error(e.code(), e.field(), e.to_string()))
                    .collect(),
            ),
            Self::Scaffold(e) => (
                match e {
                    ScaffoldError::ForkDowngrade { .. } => "downgrade",
                    _ => "io",
                },
                vec![error(e.code(), None, e.to_string())],
            ),
        };
        Json::Object(vec![
            ("ok", Json::Bool(false)),
            ("error_kind", text(kind)),
            ("errors", Json::Array(errors)),
        ])
    }
}

#[cfg(test)]
mod tests;
