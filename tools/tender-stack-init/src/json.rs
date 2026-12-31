//! Spec: specs/deployment-and-bootstrap.md: what `tender-stack init --json` prints.

pub use tender_stack_core::json::Json;

use crate::model::Deployment;
use crate::next_steps::steps;
use crate::scaffold::{Report, ScaffoldError, Target};
use crate::validate::{ValidationError, Warning};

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

fn refused(kind: &str, errors: Vec<Json>) -> Json {
    Json::Object(vec![
        ("ok", Json::Bool(false)),
        ("error_kind", text(kind)),
        ("errors", Json::Array(errors)),
    ])
}

fn error(code: &'static str, field: Option<String>, message: String) -> Json {
    let [code, message] = coded(code, message);
    Json::Object(vec![
        code,
        ("field", field.map_or(Json::Null, Json::String)),
        message,
    ])
}

/// The report of a command line that could not be read.
pub fn usage(code: &'static str, field: Option<&str>, message: String) -> Json {
    refused(
        "usage",
        vec![error(code, field.map(str::to_owned), message)],
    )
}

/// Why nothing, or not everything, was written.
#[derive(Debug)]
pub enum Failure {
    Validation(Vec<ValidationError>),
    Scaffold(ScaffoldError),
}

impl Failure {
    pub fn to_json(&self) -> Json {
        let (kind, errors) = match self {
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
        refused(kind, errors)
    }
}

#[cfg(test)]
mod tests;
