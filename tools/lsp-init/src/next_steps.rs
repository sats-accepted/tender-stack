//! Spec 11: what `lsp-init` says once it has written a deployment.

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

/// Lines for stderr; none for stdout, which carries the file.
pub fn next_steps(target: &Target, deployment: &Deployment, report: &Report) -> String {
    let mut out = String::new();
    match target {
        Target::Stdout => {}
        Target::File { path, .. } => {
            let _ = writeln!(out, "lsp-init: wrote {}", path.display());
            secrets(&mut out, deployment);
        }
        Target::Repository { dir, git, .. } => {
            if !report.kept_untracked.is_empty() {
                let files: Vec<String> = report.kept_untracked.iter().map(|f| quoted(f)).collect();
                let _ = writeln!(
                    out,
                    "lsp-init: kept files that git does not track, which the flake cannot see. Add them with:\n  git -C {} add -f -- {}",
                    shown(dir),
                    files.join(" ")
                );
            }
            let staged = match git {
                Git::Stage => "staged in git",
                Git::Skip => "not staged (--no-git)",
            };
            let _ = writeln!(
                out,
                "lsp-init: wrote into {}, {staged}: {}",
                dir.display(),
                report.written.join(", ")
            );
            let _ = writeln!(
                out,
                "Next:\n  cd {}\n  nix develop\n  just check\n  just vm",
                shown(dir)
            );
            secrets(&mut out, deployment);
            out.push_str(
                "For a real host, add its hardware-configuration.nix, then run `git add hardware-configuration.nix`.\n",
            );
        }
    }
    out
}

#[cfg(test)]
mod tests;
