//! Spec: specs/deployment-and-bootstrap.md: the host behind the engine's effects: its commands, clock and state directory.

use std::io::{ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::engine::Effects;
use crate::error::RunError;
use crate::manifest::{Manifest, Peer};
use crate::observe::{self, Balances, ChainInfo, Channel, NodeInfo, ServiceStatus};
use crate::outcome::{ConnectOutcome, Ended, OpenOutcome, Output, connect_outcome, open_outcome};
use crate::state::{State, Store};

const QUERY_DEADLINE: Duration = Duration::from_secs(30);
/// `--wait-timeout` bounds the event stream alone, not the request before it.
const OPEN_DEADLINE: Duration = Duration::from_secs(90);
const OPEN_WAIT_SECS: &str = "60";

fn drain(
    stream: Option<impl Read + Send + 'static>,
    done: mpsc::Sender<()>,
) -> Arc<Mutex<Vec<u8>>> {
    let buffer = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&buffer);
    thread::spawn(move || {
        let Some(mut stream) = stream else { return };
        let mut chunk = [0; 4096];
        loop {
            match stream.read(&mut chunk) {
                Ok(0) => break,
                Ok(read) => {
                    if let Ok(mut sink) = sink.lock() {
                        sink.extend_from_slice(&chunk[..read]);
                    }
                }
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(_) => break,
            }
        }
        let _ = done.send(());
    });
    buffer
}

fn collected(buffer: &Mutex<Vec<u8>>) -> String {
    buffer
        .lock()
        .map(|b| String::from_utf8_lossy(&b).into_owned())
        .unwrap_or_default()
}

/// Runs `program` with no input, killing it at the deadline. What it had written by then is kept.
pub fn run(program: &Path, args: &[&str], deadline: Duration) -> Output {
    let spawned = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn();
    let mut child = match spawned {
        Ok(child) => child,
        Err(e) => {
            return Output {
                ended: Ended::NotStarted(e.to_string()),
                stdout: String::new(),
                stderr: String::new(),
            };
        }
    };
    let (done, drained) = mpsc::channel();
    let stdout = drain(child.stdout.take(), done.clone());
    let stderr = drain(child.stderr.take(), done);
    let until = Instant::now() + deadline;
    let ended = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status.code().map_or(Ended::Signaled, Ended::Exited),
            Ok(None) if Instant::now() < until => thread::sleep(Duration::from_millis(20)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                break Ended::DeadlineExceeded;
            }
        }
    };
    // A grandchild of a killed wrapper keeps the pipes open, so wait for them only briefly.
    for _ in 0..2 {
        let _ = drained.recv_timeout(Duration::from_secs(1));
    }
    Output {
        ended,
        stdout: collected(&stdout),
        stderr: collected(&stderr),
    }
}

pub struct Host<'a> {
    pub manifest: &'a Manifest,
    pub store: Store,
}

fn command_name(program: &Path, args: &[&str]) -> String {
    let name = program.file_name().map_or_else(
        || program.display().to_string(),
        |n| n.to_string_lossy().into_owned(),
    );
    format!("{name} {}", args.first().copied().unwrap_or_default())
}

/// The parsed output of a command that exits with one of `codes`.
fn query<T>(
    program: &Path,
    args: &[&str],
    codes: &[i32],
    parse: fn(&str) -> Result<T, String>,
) -> Result<T, RunError> {
    let output = run(program, args, QUERY_DEADLINE);
    let command = command_name(program, args);
    match output.ended {
        Ended::Exited(code) if codes.contains(&code) => {
            parse(&output.stdout).map_err(|detail| RunError::Output { command, detail })
        }
        _ => Err(RunError::Command {
            command,
            detail: output.failure(),
        }),
    }
}

impl Host<'_> {
    fn node_cli(&self) -> Result<&PathBuf, RunError> {
        self.manifest
            .node
            .as_ref()
            .map(|n| &n.cli)
            .ok_or_else(|| RunError::Command {
                command: "ldk-server-cli".into(),
                detail: "this deployment runs no Lightning node".into(),
            })
    }

    fn node_query<T>(
        &self,
        command: &str,
        parse: fn(&str) -> Result<T, String>,
    ) -> Result<T, RunError> {
        query(self.node_cli()?, &[command], &[0], parse)
    }

    fn node_run(&self, args: &[&str], deadline: Duration) -> Output {
        match self.node_cli() {
            Ok(cli) => run(cli, args, deadline),
            Err(e) => Output {
                ended: Ended::NotStarted(e.to_string()),
                stdout: String::new(),
                stderr: String::new(),
            },
        }
    }
}

impl Effects for Host<'_> {
    fn service_status(&mut self) -> Result<ServiceStatus, RunError> {
        // --check exits 1 where a unit is unhealthy, and prints the same report.
        query(
            &self.manifest.tender_stack,
            &["status", "--json", "--check"],
            &[0, 1],
            observe::service_status,
        )
    }

    fn chain_info(&mut self) -> Result<ChainInfo, RunError> {
        query(
            &self.manifest.bitcoin_cli,
            &["getblockchaininfo"],
            &[0],
            observe::chain_info,
        )
    }

    fn node_info(&mut self) -> Result<NodeInfo, RunError> {
        self.node_query("get-node-info", observe::node_info)
    }

    fn channels(&mut self) -> Result<Vec<Channel>, RunError> {
        self.node_query("list-channels", observe::channels)
    }

    fn balances(&mut self) -> Result<Balances, RunError> {
        self.node_query("get-balances", observe::balances)
    }

    fn new_address(&mut self) -> Result<String, RunError> {
        self.node_query("onchain-receive", observe::address)
    }

    fn connect(&mut self, peer: &Peer) -> ConnectOutcome {
        connect_outcome(&self.node_run(
            &["connect-peer", &peer.pubkey, &peer.address],
            QUERY_DEADLINE,
        ))
    }

    fn open(&mut self, peer: &Peer) -> OpenOutcome {
        let amount = format!("{}sat", peer.capacity_sats);
        let mut args = vec!["open-channel", &peer.pubkey, &peer.address, &amount];
        if peer.announce {
            args.push("--announce-channel");
        }
        args.extend(["--wait", "--wait-timeout", OPEN_WAIT_SECS]);
        open_outcome(&self.node_run(&args, OPEN_DEADLINE))
    }

    fn now(&mut self) -> String {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_secs())
            .to_string()
    }

    fn save(&mut self, state: &State) -> Result<(), RunError> {
        self.store.save(state)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_command_past_its_deadline_is_killed_and_its_output_kept() {
        let started = Instant::now();
        let output = run(
            Path::new("/bin/sh"),
            &["-c", "echo begun >&2; exec sleep 30"],
            Duration::from_millis(500),
        );
        assert_eq!(output.ended, Ended::DeadlineExceeded);
        assert_eq!(output.stderr, "begun\n");
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn a_missing_program_did_not_start() {
        let output = run(Path::new("/nonexistent"), &[], QUERY_DEADLINE);
        assert!(matches!(output.ended, Ended::NotStarted(_)));
    }
}
