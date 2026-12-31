//! Spec: specs/deployment-and-bootstrap.md: what `tender-stack init` says once it has written a deployment.

use std::fmt::Write as _;
use std::path::Path;

use crate::model::Deployment;
use crate::scaffold::{Git, Report, Target};

/// A word of a shell command.
fn quoted(word: &str) -> String {
    let plain = |c: char| c.is_ascii_alphanumeric() || "/._-".contains(c);
    if !word.is_empty() && word.chars().all(plain) {
        word.to_owned()
    } else {
        format!("'{}'", word.replace('\'', r"'\''"))
    }
}

fn shown(path: &Path) -> String {
    quoted(&path.display().to_string())
}

fn secrets(out: &mut String, deployment: &Deployment) {
    let paths = deployment.secret_paths();
    if paths.is_empty() {
        return;
    }
    out.push_str("Create these files on the target host before deploying to it:\n");
    for (key, path) in paths {
        let _ = writeln!(out, "  {path}  ({key})");
    }
}

fn add_command(dir: &Path, files: &[String]) -> String {
    let files: Vec<String> = files.iter().map(|f| quoted(f)).collect();
    format!("git -C {} add -f -- {}", shown(dir), files.join(" "))
}

const LOCAL: [&str; 3] = ["nix develop", "just check", "just vm"];

const REAL_HOST: &str = "For a real host, add its hardware-configuration.nix, then run `git add hardware-configuration.nix`.";

/// The same advice as `next_steps`, one command or instruction each, for `--json`.
pub fn steps(target: &Target, deployment: &Deployment, report: &Report) -> Vec<String> {
    let mut steps = Vec::new();
    if let Target::Repository { dir, .. } = target {
        if !report.kept_untracked.is_empty() {
            steps.push(add_command(dir, &report.kept_untracked));
        }
        steps.push(format!("cd {}", shown(dir)));
        steps.extend(LOCAL.map(str::to_owned));
    }
    if !deployment.secret_paths().is_empty() {
        steps.push(
            "Create every file in secret_paths on the target host before deploying to it."
                .to_owned(),
        );
    }
    if matches!(target, Target::Repository { .. }) {
        steps.push(REAL_HOST.to_owned());
    }
    steps
}

/// Lines for stderr; none for stdout, which carries the file.
pub fn next_steps(target: &Target, deployment: &Deployment, report: &Report) -> String {
    let mut out = String::new();
    match target {
        Target::Stdout => {}
        Target::File { path, .. } => {
            let _ = writeln!(out, "tender-stack init: wrote {}", path.display());
            secrets(&mut out, deployment);
        }
        Target::Repository { dir, git, .. } => {
            if !report.kept_untracked.is_empty() {
                let _ = writeln!(
                    out,
                    "tender-stack init: kept files that git does not track, which the flake cannot see. Add them with:\n  {}",
                    add_command(dir, &report.kept_untracked)
                );
            }
            let staged = match git {
                Git::Stage => "staged in git",
                Git::Skip => "not staged (--no-git)",
            };
            let _ = writeln!(
                out,
                "tender-stack init: wrote into {}, {staged}: {}",
                dir.display(),
                report.written.join(", ")
            );
            let _ = writeln!(out, "Next:\n  cd {}\n  {}", shown(dir), LOCAL.join("\n  "));
            secrets(&mut out, deployment);
            let _ = writeln!(out, "{REAL_HOST}");
        }
    }
    out
}

#[cfg(test)]
mod tests;
