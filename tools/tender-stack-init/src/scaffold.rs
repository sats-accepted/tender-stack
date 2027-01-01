//! Spec: specs/deployment-and-bootstrap.md: where `tender-stack init` writes, checked in full before anything is written.

use std::ffi::OsStr;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};

use crate::detect::{
    Downgrade, ExistingDeployment, ExistingError, ForkDowngrade, check_fork_downgrade,
    read_existing,
};
use crate::model::Deployment;
use crate::render::render;

/// The package bakes in the store path; a `cargo` build reads the checkout.
pub const TEMPLATE_DIR: &str = match option_env!("TENDER_STACK_TEMPLATE_DIR") {
    Some(dir) => dir,
    None => concat!(env!("CARGO_MANIFEST_DIR"), "/../../templates/default"),
};

const DEPLOYMENT_FILE: &str = "tender-stack.toml";

/// The files copied verbatim; with `tender-stack.toml` they are the whole of `templates/default`.
const TEMPLATE_FILES: [&str; 6] = [
    ".gitignore",
    "README.md",
    "flake.nix",
    "host.nix",
    "justfile",
    "vm.nix",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Overwrite {
    Refuse,
    /// Replaces `tender-stack.toml` and no other file.
    Force,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Git {
    Stage,
    Skip,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Target {
    Stdout,
    File {
        path: PathBuf,
        overwrite: Overwrite,
    },
    Repository {
        dir: PathBuf,
        overwrite: Overwrite,
        git: Git,
    },
}

#[derive(Debug)]
pub enum ScaffoldError {
    Exists {
        paths: Vec<PathBuf>,
    },
    NotADirectory {
        path: PathBuf,
    },
    Existing(ExistingError),
    ForkDowngrade {
        path: PathBuf,
        downgrade: ForkDowngrade,
    },
    Inspect {
        path: PathBuf,
        source: io::Error,
    },
    Template {
        path: PathBuf,
        source: io::Error,
    },
    CreateDir {
        path: PathBuf,
        source: io::Error,
    },
    Create {
        path: PathBuf,
        source: io::Error,
    },
    Write {
        path: PathBuf,
        source: io::Error,
    },
    Rename {
        from: PathBuf,
        to: PathBuf,
        source: io::Error,
    },
    Stdout {
        source: io::Error,
    },
    GitSpawn {
        command: String,
        dir: PathBuf,
        source: io::Error,
    },
    Git {
        command: String,
        dir: PathBuf,
        status: ExitStatus,
        stderr: String,
    },
}

impl fmt::Display for ScaffoldError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Exists { paths } => {
                let paths: Vec<String> = paths.iter().map(|p| p.display().to_string()).collect();
                write!(f, "refusing to overwrite {}", paths.join(", "))
            }
            Self::NotADirectory { path } => write!(f, "{} is not a directory", path.display()),
            Self::Existing(e) => e.fmt(f),
            Self::ForkDowngrade { path, downgrade } => write!(
                f,
                "refusing to replace {}: {downgrade}. Pass --allow-fork-downgrade only for a fresh host, or after exporting the seed, closing all channels, confirming no pending closure balances remain, sweeping on-chain funds, stopping ldk-server, and moving /var/lib/ldk-server-<network> aside (moving it with open channels can lose funds, and upstream's ldk-server refuses to start on existing fork state)",
                path.display()
            ),
            Self::Inspect { path, source } => {
                write!(f, "cannot inspect {}: {source}", path.display())
            }
            Self::Template { path, source } => {
                write!(f, "cannot read the template {}: {source}", path.display())
            }
            Self::CreateDir { path, source } => {
                write!(
                    f,
                    "cannot create the directory {}: {source}",
                    path.display()
                )
            }
            Self::Create { path, source } => {
                write!(f, "cannot create {}: {source}", path.display())
            }
            Self::Write { path, source } => write!(f, "cannot write {}: {source}", path.display()),
            Self::Rename { from, to, source } => write!(
                f,
                "cannot rename {} to {}: {source}",
                from.display(),
                to.display()
            ),
            Self::Stdout { source } => write!(f, "cannot write to stdout: {source}"),
            Self::GitSpawn {
                command,
                dir,
                source,
            } => write!(f, "cannot run {command} in {}: {source}", dir.display()),
            Self::Git {
                command,
                dir,
                status,
                stderr,
            } => write!(
                f,
                "{command} in {} failed with {status}: {}",
                dir.display(),
                stderr.trim_end()
            ),
        }
    }
}

impl std::error::Error for ScaffoldError {}

impl ScaffoldError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::Exists { .. } => "exists",
            Self::NotADirectory { .. } => "not_a_directory",
            Self::Existing(_) => "existing",
            Self::ForkDowngrade { .. } => "fork_downgrade",
            Self::Inspect { .. } => "inspect",
            Self::Template { .. } => "template",
            Self::CreateDir { .. } => "create_dir",
            Self::Create { .. } => "create",
            Self::Write { .. } => "write",
            Self::Rename { .. } => "rename",
            Self::Stdout { .. } => "stdout",
            Self::GitSpawn { .. } => "git_spawn",
            Self::Git { .. } => "git",
        }
    }
}

/// A target that passed every check, holding what it will write.
pub enum Plan {
    Stdout,
    File {
        path: PathBuf,
        existing: Option<ExistingDeployment>,
    },
    Repository(Repository),
}

pub struct Repository {
    dir: PathBuf,
    git: Git,
    existing: Option<ExistingDeployment>,
    missing: Vec<(&'static str, Vec<u8>)>,
    kept: Vec<&'static str>,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Report {
    /// Files written into the repository, and staged unless git was skipped.
    pub written: Vec<String>,
    /// Template files left as they were that git does not track.
    pub kept_untracked: Vec<String>,
    /// Template files left as they were, tracked or not.
    pub kept: Vec<String>,
    /// Whether this write ran `git init`.
    pub git_initialized: bool,
}

fn present(path: &Path) -> Result<Option<fs::Metadata>, ScaffoldError> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => Ok(Some(metadata)),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(source) => Err(ScaffoldError::Inspect {
            path: path.to_path_buf(),
            source,
        }),
    }
}

/// Writes nothing.
pub fn preflight(target: Target, template: &Path) -> Result<Plan, ScaffoldError> {
    match target {
        Target::Stdout => Ok(Plan::Stdout),
        Target::File { path, overwrite } => {
            if overwrite == Overwrite::Refuse && present(&path)?.is_some() {
                return Err(ScaffoldError::Exists { paths: vec![path] });
            }
            let existing = read_existing(&path).map_err(ScaffoldError::Existing)?;
            Ok(Plan::File { path, existing })
        }
        Target::Repository {
            dir,
            overwrite,
            git,
        } => repository(dir, template, overwrite, git).map(Plan::Repository),
    }
}

fn repository(
    dir: PathBuf,
    template: &Path,
    overwrite: Overwrite,
    git: Git,
) -> Result<Repository, ScaffoldError> {
    match fs::metadata(&dir) {
        Ok(m) if !m.is_dir() => return Err(ScaffoldError::NotADirectory { path: dir }),
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(source) => return Err(ScaffoldError::Inspect { path: dir, source }),
    }
    let mut taken = Vec::new();
    let mut missing = Vec::new();
    let mut kept = Vec::new();
    for name in TEMPLATE_FILES {
        let path = dir.join(name);
        match present(&path)? {
            None => {
                let source = template.join(name);
                let content = fs::read(&source).map_err(|e| ScaffoldError::Template {
                    path: source,
                    source: e,
                })?;
                missing.push((name, content));
            }
            Some(m) if overwrite == Overwrite::Force && !m.is_dir() => kept.push(name),
            Some(_) => taken.push(path),
        }
    }
    let deployment = dir.join(DEPLOYMENT_FILE);
    if overwrite == Overwrite::Refuse && present(&deployment)?.is_some() {
        taken.push(deployment.clone());
    }
    if !taken.is_empty() {
        return Err(ScaffoldError::Exists { paths: taken });
    }
    let existing = read_existing(&deployment).map_err(ScaffoldError::Existing)?;
    if git == Git::Stage {
        // A missing git must not leave a scaffold nothing tracks.
        run_git(Path::new("."), &["--version"])?;
    }
    Ok(Repository {
        dir,
        git,
        existing,
        missing,
        kept,
    })
}

impl Plan {
    /// The `tender-stack.toml` this would replace.
    pub fn existing(&self) -> Option<&ExistingDeployment> {
        match self {
            Self::Stdout => None,
            Self::File { existing, .. } => existing.as_ref(),
            Self::Repository(r) => r.existing.as_ref(),
        }
    }

    pub fn write(
        self,
        deployment: &Deployment,
        downgrade: Downgrade,
    ) -> Result<Report, ScaffoldError> {
        let guard = |path: &Path, existing: Option<&ExistingDeployment>| match existing {
            Some(existing) if downgrade == Downgrade::Refuse => {
                check_fork_downgrade(existing, deployment.profile.kind(), deployment.network)
                    .map_err(|downgrade| ScaffoldError::ForkDowngrade {
                        path: path.to_path_buf(),
                        downgrade,
                    })
            }
            _ => Ok(()),
        };
        let toml = render(deployment);
        match self {
            Self::Stdout => {
                let mut out = io::stdout().lock();
                out.write_all(toml.as_bytes())
                    .and_then(|()| out.flush())
                    .map_err(|source| ScaffoldError::Stdout { source })?;
                Ok(Report::default())
            }
            Self::File { path, existing } => {
                guard(&path, existing.as_ref())?;
                match existing {
                    Some(_) => replace(&path, toml.as_bytes())?,
                    None => create(&path, toml.as_bytes())?,
                }
                Ok(Report::default())
            }
            Self::Repository(r) => {
                let path = r.dir.join(DEPLOYMENT_FILE);
                guard(&path, r.existing.as_ref())?;
                r.write(&path, toml.as_bytes())
            }
        }
    }
}

impl Repository {
    fn write(self, deployment: &Path, toml: &[u8]) -> Result<Report, ScaffoldError> {
        create_dirs(&self.dir)?;
        let mut written = Vec::new();
        for (name, content) in &self.missing {
            let path = self.dir.join(name);
            create(&path, content)?;
            set_mode(&path, 0o644)?;
            written.push(*name);
        }
        // Last, so a failure above leaves the old deployment in place.
        if self.existing.is_some() {
            replace(deployment, toml)?;
        } else {
            create(deployment, toml)?;
            set_mode(deployment, 0o644)?;
        }
        written.push(DEPLOYMENT_FILE);

        let owned = |names: &[&str]| names.iter().map(|&name| name.to_owned()).collect();
        let mut report = Report {
            written: owned(&written),
            kept: owned(&self.kept),
            ..Report::default()
        };
        if self.git == Git::Skip {
            return Ok(report);
        }
        if present(&self.dir.join(".git"))?.is_none() {
            run_git(&self.dir, &["init", "-q", "-b", "main"])?;
            report.git_initialized = true;
        }
        let mut add = vec!["add", "-f", "--"];
        add.extend(&written);
        run_git(&self.dir, &add)?;
        if !self.kept.is_empty() {
            let mut list = vec!["ls-files", "--others", "-z", "--"];
            list.extend(self.kept);
            report.kept_untracked = run_git(&self.dir, &list)?
                .split_terminator('\0')
                .map(str::to_owned)
                .collect();
        }
        Ok(report)
    }
}

fn set_mode(path: &Path, mode: u32) -> Result<(), ScaffoldError> {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).map_err(|source| {
        ScaffoldError::Write {
            path: path.to_path_buf(),
            source,
        }
    })
}

/// Each directory this creates is 0755 whatever the umask; one that exists keeps its mode.
fn create_dirs(dir: &Path) -> Result<(), ScaffoldError> {
    let mut missing = Vec::new();
    for ancestor in dir.ancestors() {
        if ancestor.as_os_str() == OsStr::new("") || present(ancestor)?.is_some() {
            break;
        }
        missing.push(ancestor);
    }
    fs::create_dir_all(dir).map_err(|source| ScaffoldError::CreateDir {
        path: dir.to_path_buf(),
        source,
    })?;
    missing.into_iter().try_for_each(|d| set_mode(d, 0o755))
}

fn create(path: &Path, content: &[u8]) -> Result<(), ScaffoldError> {
    let path_buf = || path.to_path_buf();
    // create_new refuses a symlink as well as a file.
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
        .map_err(|source| match source.kind() {
            io::ErrorKind::AlreadyExists => ScaffoldError::Exists {
                paths: vec![path_buf()],
            },
            _ => ScaffoldError::Create {
                path: path_buf(),
                source,
            },
        })?;
    file.write_all(content)
        .and_then(|()| file.sync_all())
        .map_err(|source| ScaffoldError::Write {
            path: path_buf(),
            source,
        })
}

/// Atomic: `path` holds the old content or the new, never part of either.
fn replace(path: &Path, content: &[u8]) -> Result<(), ScaffoldError> {
    let mut name = OsStr::new(".").to_owned();
    name.push(path.file_name().unwrap_or_default());
    name.push(format!(".{}.tmp", std::process::id()));
    let temporary = path.with_file_name(name);
    create(&temporary, content)?;
    let replaced = set_mode(&temporary, 0o644).and_then(|()| {
        fs::rename(&temporary, path).map_err(|source| ScaffoldError::Rename {
            from: temporary.clone(),
            to: path.to_path_buf(),
            source,
        })
    });
    if replaced.is_err() {
        // The error being returned is the one to report.
        let _ = fs::remove_file(&temporary);
    }
    replaced
}

/// Runs git with no `GIT_*` variable, any of which could point it at another repository.
fn run_git(dir: &Path, args: &[&str]) -> Result<String, ScaffoldError> {
    let command = format!("git {}", args.join(" "));
    let mut git = Command::new("git");
    git.args(args).current_dir(dir).stdin(Stdio::null());
    for (name, _) in std::env::vars_os() {
        if name.as_encoded_bytes().starts_with(b"GIT_") {
            git.env_remove(name);
        }
    }
    let output = git.output().map_err(|source| ScaffoldError::GitSpawn {
        command: command.clone(),
        dir: dir.to_path_buf(),
        source,
    })?;
    if !output.status.success() {
        return Err(ScaffoldError::Git {
            command,
            dir: dir.to_path_buf(),
            status: output.status,
            stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        });
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}

#[cfg(test)]
mod tests;
