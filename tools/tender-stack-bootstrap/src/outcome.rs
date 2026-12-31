//! Spec: specs/deployment-and-bootstrap.md: what `connect-peer` and `open-channel --wait` did, from how they ended.

use tender_stack_core::json::JsonValue;

use crate::rejection::{MinKind, peer_minimum, printable};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Ended {
    Exited(i32),
    Signaled,
    DeadlineExceeded,
    NotStarted(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Output {
    pub ended: Ended,
    pub stdout: String,
    pub stderr: String,
}

impl Output {
    pub fn succeeded(&self) -> bool {
        self.ended == Ended::Exited(0)
    }

    /// How it ended and the first line it wrote to stderr.
    pub fn failure(&self) -> String {
        let ended = match &self.ended {
            Ended::Exited(code) => format!("exit {code}"),
            Ended::Signaled => "killed by a signal".into(),
            Ended::DeadlineExceeded => "no answer before the deadline".into(),
            Ended::NotStarted(cause) => format!("cannot run: {cause}"),
        };
        match self.stderr.lines().find(|l| !l.trim().is_empty()) {
            Some(line) => format!("{ended}: {}", printable(line.trim())),
            None => ended,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConnectOutcome {
    Connected,
    Failed { reason: String },
}

pub fn connect_outcome(output: &Output) -> ConnectOutcome {
    if output.succeeded() {
        ConnectOutcome::Connected
    } else {
        ConnectOutcome::Failed {
            reason: output.failure(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenOutcome {
    BroadcastPending {
        user_channel_id: String,
        funding_txo: String,
    },
    CounterpartyMinRejected {
        observed_min_sats: u64,
        kind: MinKind,
        peer_msg: String,
    },
    CounterpartyRejected {
        peer_msg: String,
    },
    HolderFundingFailed {
        reason: String,
    },
    OpenFailed {
        reason: String,
    },
    LocalRefusal {
        reason: String,
    },
    InsufficientFunds {
        reason: String,
    },
    PeerDisconnected {
        reason: String,
    },
    TimedOut {
        user_channel_id: Option<String>,
    },
    Unknown {
        exit_code: Option<i32>,
        detail: String,
    },
}

/// ldk-node's `Display` of `Error::InsufficientFunds`.
const INSUFFICIENT_FUNDS: &str =
    "The available funds are insufficient to complete the given operation.";
/// ldk-node's `Display` of `Error::ConnectionFailed`.
const CONNECTION_CLOSED: &str = "Network connection closed.";

fn initiated(stderr: &str) -> Option<String> {
    stderr
        .lines()
        .find_map(|l| l.strip_prefix("Channel open initiated: "))
        .and_then(|rest| rest.split_whitespace().next())
        .map(printable)
}

/// The `ChannelStateChanged` event a failed wait prints.
fn failed_event(stdout: &str) -> Option<OpenOutcome> {
    let event = JsonValue::parse(stdout).ok()?;
    event.get("user_channel_id")?.as_str()?;
    let reason = event.get("reason");
    let details = reason.and_then(|r| r.get("details"));
    let message = reason
        .and_then(|r| r.get("message"))
        .and_then(JsonValue::as_str)
        .filter(|m| !m.is_empty())
        .unwrap_or("no reason given");

    let counterparty = details
        .and_then(|d| d.get("counterparty_force_closed"))
        .and_then(|d| d.get("peer_msg"))
        .and_then(JsonValue::as_str);
    if let Some(peer_msg) = counterparty {
        let minimum = peer_minimum(peer_msg);
        let peer_msg = printable(peer_msg);
        return Some(match minimum {
            Some(min) => OpenOutcome::CounterpartyMinRejected {
                observed_min_sats: min.sats,
                kind: min.kind,
                peer_msg,
            },
            None => OpenOutcome::CounterpartyRejected { peer_msg },
        });
    }
    let reason = printable(message);
    Some(
        if details.and_then(|d| d.get("holder_force_closed")).is_some() {
            OpenOutcome::HolderFundingFailed { reason }
        } else {
            OpenOutcome::OpenFailed { reason }
        },
    )
}

/// A request the server answered with a refusal. Its other errors, and the client's own,
/// leave open whether `create_channel` ran.
fn refusal(output: &Output) -> Option<OpenOutcome> {
    output.stderr.lines().find_map(|line| {
        if let Some(message) = line.strip_prefix("Error (Lightning Error): ") {
            let reason = printable(message);
            Some(match message {
                INSUFFICIENT_FUNDS => OpenOutcome::InsufficientFunds { reason },
                CONNECTION_CLOSED => OpenOutcome::PeerDisconnected { reason },
                _ => OpenOutcome::LocalRefusal { reason },
            })
        } else {
            line.strip_prefix("Error (Invalid Request): ")
                .map(|message| OpenOutcome::LocalRefusal {
                    reason: printable(message),
                })
        }
    })
}

/// Total over every way the command ends.
pub fn open_outcome(output: &Output) -> OpenOutcome {
    let unknown = || OpenOutcome::Unknown {
        exit_code: match output.ended {
            Ended::Exited(code) => Some(code),
            _ => None,
        },
        detail: output.failure(),
    };
    match output.ended {
        Ended::Exited(0) => {
            let event = JsonValue::parse(&output.stdout).ok();
            let text = |key| {
                event
                    .as_ref()
                    .and_then(|e| e.get(key))
                    .and_then(JsonValue::as_str)
                    .filter(|s| !s.is_empty())
                    .map(printable)
            };
            match (text("user_channel_id"), text("funding_txo")) {
                (Some(user_channel_id), Some(funding_txo)) => OpenOutcome::BroadcastPending {
                    user_channel_id,
                    funding_txo,
                },
                _ => unknown(),
            }
        }
        Ended::Exited(1) => match initiated(&output.stderr) {
            Some(id) => OpenOutcome::TimedOut {
                user_channel_id: Some(id),
            },
            None => refusal(output).unwrap_or_else(unknown),
        },
        Ended::Exited(2) => failed_event(&output.stdout).unwrap_or_else(unknown),
        Ended::Exited(3) => OpenOutcome::TimedOut {
            user_channel_id: initiated(&output.stderr),
        },
        _ => unknown(),
    }
}

#[cfg(test)]
mod tests;
