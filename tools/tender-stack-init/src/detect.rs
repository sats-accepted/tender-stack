//! Spec: specs/deployment-and-bootstrap.md: what an existing `tender-stack.toml` says it deploys, and the fork-downgrade guard.

use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::model::{Network, ProfileKind};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExistingProfile {
    Known(ProfileKind),
    Unrecognized,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExistingNetwork {
    Known(Network),
    Absent,
    Unrecognized,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ExistingDeployment {
    pub profile: ExistingProfile,
    pub network: ExistingNetwork,
}

/// Whether the operator accepts moving a `full-lsp` node onto upstream's package.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Downgrade {
    Refuse,
    Allow,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ForkDowngrade {
    pub existing: ExistingDeployment,
    pub target: ProfileKind,
}

impl fmt::Display for ForkDowngrade {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let existing = match self.existing.profile {
            ExistingProfile::Known(profile) => profile.as_str(),
            ExistingProfile::Unrecognized => "of a profile that cannot be read",
        };
        write!(
            f,
            "the existing file is {existing}: {} selects upstream's ldk-server on state written by our fork, which is untested and unsafe and refused at runtime by the ldk-server state guard (specs/ldk-server-fork.md)",
            self.target
        )
    }
}

pub fn check_fork_downgrade(
    existing: &ExistingDeployment,
    profile: ProfileKind,
    network: Network,
) -> Result<(), ForkDowngrade> {
    let may_be_fork = matches!(
        existing.profile,
        ExistingProfile::Known(ProfileKind::FullLsp) | ExistingProfile::Unrecognized
    );
    let runs_upstream = matches!(profile, ProfileKind::PrivateNode | ProfileKind::RoutingNode);
    let may_share_state = match existing.network {
        ExistingNetwork::Known(n) => n == network,
        ExistingNetwork::Absent | ExistingNetwork::Unrecognized => true,
    };
    if may_be_fork && runs_upstream && may_share_state {
        Err(ForkDowngrade {
            existing: *existing,
            target: profile,
        })
    } else {
        Ok(())
    }
}

#[derive(Debug)]
pub enum ExistingError {
    Read { path: PathBuf, source: io::Error },
    Symlink { path: PathBuf },
    NotAFile { path: PathBuf },
}

impl fmt::Display for ExistingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Read { path, source } => write!(f, "cannot read {}: {source}", path.display()),
            Self::Symlink { path } => {
                write!(f, "refusing to replace the symlink {}", path.display())
            }
            Self::NotAFile { path } => write!(f, "{} is not a regular file", path.display()),
        }
    }
}

impl std::error::Error for ExistingError {}

/// `None` only when nothing is at `path`. A symlink is refused, not followed.
pub fn read_existing(path: &Path) -> Result<Option<ExistingDeployment>, ExistingError> {
    let read_error = |source| ExistingError::Read {
        path: path.to_path_buf(),
        source,
    };
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(read_error(e)),
    };
    if metadata.is_symlink() {
        return Err(ExistingError::Symlink {
            path: path.to_path_buf(),
        });
    }
    // Reading a FIFO would block.
    if !metadata.is_file() {
        return Err(ExistingError::NotAFile {
            path: path.to_path_buf(),
        });
    }
    let text = fs::read_to_string(path).map_err(read_error)?;
    Ok(Some(detect(&text)))
}

/// Reads `profile` and `network` above the first table. Anything it cannot follow there
/// makes both `Unrecognized`, so the guard errs towards refusing.
pub fn detect(text: &str) -> ExistingDeployment {
    let Some((profile, network)) = top_level(text) else {
        return ExistingDeployment {
            profile: ExistingProfile::Unrecognized,
            network: ExistingNetwork::Unrecognized,
        };
    };
    ExistingDeployment {
        profile: match profile {
            Some(Value::String(s)) => {
                ProfileKind::parse(&s).map_or(ExistingProfile::Unrecognized, ExistingProfile::Known)
            }
            Some(Value::Other) | None => ExistingProfile::Unrecognized,
        },
        network: match network {
            Some(Value::String(s)) => {
                Network::parse(&s).map_or(ExistingNetwork::Unrecognized, ExistingNetwork::Known)
            }
            Some(Value::Other) => ExistingNetwork::Unrecognized,
            None => ExistingNetwork::Absent,
        },
    }
}

enum Value {
    String(String),
    Other,
}

/// `profile` and `network`, or `None` when the text is not TOML this can follow.
fn top_level(text: &str) -> Option<(Option<Value>, Option<Value>)> {
    let mut c = Cursor(text.strip_prefix('\u{feff}').unwrap_or(text));
    let (mut profile, mut network) = (None, None);
    loop {
        c.trivia();
        if c.0.is_empty() || c.0.starts_with('[') {
            return Some((profile, network));
        }
        let key = c.key()?;
        let mut dotted = false;
        c.blanks();
        while c.eat(".") {
            c.blanks();
            c.key()?;
            c.blanks();
            dotted = true;
        }
        if !c.eat("=") {
            return None;
        }
        c.blanks();
        let value = c.value()?;
        c.blanks();
        c.comment();
        if !c.0.is_empty() && !c.newline() {
            return None;
        }
        let slot = match key.as_str() {
            "profile" => &mut profile,
            "network" => &mut network,
            _ => continue,
        };
        // A key defined twice is not TOML.
        if slot.is_some() {
            return None;
        }
        *slot = Some(if dotted { Value::Other } else { value });
    }
}

struct Cursor<'a>(&'a str);

impl Cursor<'_> {
    fn peek(&self) -> Option<char> {
        self.0.chars().next()
    }

    fn bump(&mut self) -> Option<char> {
        let c = self.peek()?;
        self.0 = &self.0[c.len_utf8()..];
        Some(c)
    }

    fn eat(&mut self, prefix: &str) -> bool {
        match self.0.strip_prefix(prefix) {
            Some(rest) => {
                self.0 = rest;
                true
            }
            None => false,
        }
    }

    fn blanks(&mut self) {
        self.0 = self.0.trim_start_matches([' ', '\t']);
    }

    fn newline(&mut self) -> bool {
        self.eat("\n") || self.eat("\r\n")
    }

    fn comment(&mut self) {
        if self.0.starts_with('#') {
            let end = self.0.find(['\r', '\n']).unwrap_or(self.0.len());
            self.0 = &self.0[end..];
        }
    }

    /// Blanks, newlines and comments.
    fn trivia(&mut self) {
        loop {
            self.blanks();
            self.comment();
            if !self.newline() {
                return;
            }
        }
    }

    fn key(&mut self) -> Option<String> {
        match self.peek()? {
            '"' if !self.0.starts_with("\"\"\"") => self.basic(),
            '\'' if !self.0.starts_with("'''") => self.literal(),
            _ => {
                let end = self
                    .0
                    .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_' || c == '-'))
                    .unwrap_or(self.0.len());
                let (key, rest) = self.0.split_at(end);
                self.0 = rest;
                (!key.is_empty()).then(|| key.to_owned())
            }
        }
    }

    fn value(&mut self) -> Option<Value> {
        if matches!(self.peek(), Some('"' | '\'')) {
            self.string().map(Value::String)
        } else {
            self.skip_other().map(|()| Value::Other)
        }
    }

    fn string(&mut self) -> Option<String> {
        if self.0.starts_with("\"\"\"") {
            self.multiline('"')
        } else if self.0.starts_with("'''") {
            self.multiline('\'')
        } else if self.0.starts_with('"') {
            self.basic()
        } else {
            self.literal()
        }
    }

    fn basic(&mut self) -> Option<String> {
        self.bump()?;
        let mut out = String::new();
        loop {
            match self.bump()? {
                '"' => return Some(out),
                '\\' => out.push(self.escape()?),
                '\r' | '\n' => return None,
                c => out.push(c),
            }
        }
    }

    fn literal(&mut self) -> Option<String> {
        self.bump()?;
        let end = self.0.find(['\'', '\r', '\n'])?;
        let out = self.0[..end].to_owned();
        self.0 = &self.0[end..];
        self.eat("'").then_some(out)
    }

    fn multiline(&mut self, quote: char) -> Option<String> {
        self.0 = &self.0[3..];
        self.newline();
        let mut out = String::new();
        loop {
            let quotes = self.0.chars().take_while(|c| *c == quote).count();
            if quotes >= 3 {
                // Up to two quotes may sit against the closing delimiter.
                if quotes > 5 {
                    return None;
                }
                out.extend(std::iter::repeat_n(quote, quotes - 3));
                self.0 = &self.0[quotes..];
                return Some(out);
            }
            match self.bump()? {
                '\\' if quote == '"' => {
                    let after = self.0.trim_start_matches([' ', '\t']);
                    if after.starts_with('\n') || after.starts_with("\r\n") {
                        self.0 = after.trim_start_matches([' ', '\t', '\r', '\n']);
                    } else {
                        out.push(self.escape()?);
                    }
                }
                c => out.push(c),
            }
        }
    }

    fn escape(&mut self) -> Option<char> {
        let digits = match self.bump()? {
            'b' => return Some('\u{8}'),
            't' => return Some('\t'),
            'n' => return Some('\n'),
            'f' => return Some('\u{c}'),
            'r' => return Some('\r'),
            '"' => return Some('"'),
            '\\' => return Some('\\'),
            'u' => 4,
            'U' => 8,
            _ => return None,
        };
        let hex = self.0.get(..digits)?;
        if !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        self.0 = &self.0[digits..];
        char::from_u32(u32::from_str_radix(hex, 16).ok()?)
    }

    /// A number, boolean, date, array or inline table, up to the end of its line.
    fn skip_other(&mut self) -> Option<()> {
        let mut depth = 0_usize;
        let mut seen = false;
        loop {
            match self.peek() {
                None => break,
                Some('"' | '\'') => {
                    self.string()?;
                }
                Some('#') if depth == 0 => break,
                Some('#') => self.comment(),
                Some('\r' | '\n') if depth == 0 => break,
                Some(c) => {
                    match c {
                        '[' | '{' => depth += 1,
                        ']' | '}' => depth = depth.checked_sub(1)?,
                        _ => {}
                    }
                    self.bump();
                }
            }
            seen = true;
        }
        (seen && depth == 0).then_some(())
    }
}

#[cfg(test)]
mod tests;
