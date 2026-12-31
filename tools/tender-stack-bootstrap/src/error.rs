//! Spec: specs/deployment-and-bootstrap.md: every way a run ends other than ready or paused.

use std::fmt;
use std::path::PathBuf;

use tender_stack_core::keyword_enum;

keyword_enum!(ErrorKind {
    Usage => "usage",
    Runtime => "runtime",
    LockBusy => "lock_busy",
    CorruptState => "corrupt_state",
});

impl ErrorKind {
    pub fn exit_code(self) -> u8 {
        match self {
            Self::Usage => 2,
            Self::Runtime | Self::LockBusy | Self::CorruptState => 1,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RunError {
    /// The command line cannot be read, or asks for something the state does not allow.
    Usage {
        code: &'static str,
        message: String,
    },
    Manifest {
        path: PathBuf,
        detail: String,
    },
    LockBusy {
        path: PathBuf,
    },
    CorruptState {
        path: PathBuf,
        detail: String,
    },
    StateIo {
        operation: &'static str,
        path: PathBuf,
        cause: String,
    },
    /// A command that did not succeed.
    Command {
        command: String,
        detail: String,
    },
    /// A command that succeeded and printed something else than expected.
    Output {
        command: String,
        detail: String,
    },
    PeerUnreachable {
        pubkey: String,
        attempts: u32,
        reason: String,
    },
}

impl RunError {
    pub fn kind(&self) -> ErrorKind {
        match self {
            Self::Usage { .. } => ErrorKind::Usage,
            Self::LockBusy { .. } => ErrorKind::LockBusy,
            Self::CorruptState { .. } => ErrorKind::CorruptState,
            Self::Manifest { .. }
            | Self::StateIo { .. }
            | Self::Command { .. }
            | Self::Output { .. }
            | Self::PeerUnreachable { .. } => ErrorKind::Runtime,
        }
    }

    pub fn code(&self) -> &'static str {
        match self {
            Self::Usage { code, .. } => code,
            Self::Manifest { .. } => "manifest",
            Self::LockBusy { .. } => "lock_busy",
            Self::CorruptState { .. } => "corrupt_state",
            Self::StateIo { .. } => "state_io",
            Self::Command { .. } => "command_failed",
            Self::Output { .. } => "unexpected_output",
            Self::PeerUnreachable { .. } => "peer_unreachable",
        }
    }
}

impl fmt::Display for RunError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Usage { message, .. } => f.write_str(message),
            Self::Manifest { path, detail } => {
                write!(f, "cannot use the manifest {}: {detail}", path.display())
            }
            Self::LockBusy { path } => write!(
                f,
                "another tender-stack bootstrap holds {}: wait for it or stop it",
                path.display()
            ),
            Self::CorruptState { path, detail } => write!(
                f,
                "{} is not a state file this version reads: {detail}. It is left as it is",
                path.display()
            ),
            Self::StateIo {
                operation,
                path,
                cause,
            } => write!(f, "cannot {operation} {}: {cause}", path.display()),
            Self::Command { command, detail } => write!(f, "{command} failed: {detail}"),
            Self::Output { command, detail } => {
                write!(f, "unexpected output from {command}: {detail}")
            }
            Self::PeerUnreachable {
                pubkey,
                attempts,
                reason,
            } => write!(
                f,
                "cannot keep a connection to peer {pubkey} after {attempts} attempts: {reason}"
            ),
        }
    }
}

impl std::error::Error for RunError {}
