//! Spec: specs/deployment-and-bootstrap.md: the thin shell that asks systemd and the services.

use std::fs::File;
use std::io::{self, Read, Write as _};
use std::net::{TcpStream, ToSocketAddrs};
use std::os::unix::process::ExitStatusExt;
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tender_stack_core::json::JsonValue;

use crate::manifest::{Check, Daemon, Kind, Manifest, Tools, WireguardCheck};
use crate::routes::classify_overlaps;
use crate::verdict::{
    CheckStatus, Details, HttpFailure, Networks, ProbeError, Report, Shown, TIMEOUT_SECS,
    UnitStatus, bitcoind_chain, check_verdict, daemon_reason, error_value, excerpt, last_backup,
    ldk_balances, ldk_channels, ldk_funding_coins, ldk_node, ldk_utxo_pool_status, object,
    parse_show, parse_trigger, rgs_snapshot_stats, rgs_utxo_check_stats, string, unit_path,
};

const TIMEOUT: Duration = Duration::from_secs(TIMEOUT_SECS);
/// Far above an Esplora tip height response.
const MAX_RESPONSE: usize = 8192;
/// Far above a `last-run.json` UTXO pool status file.
const MAX_STATUS_FILE: u64 = 16384;
/// Bytes of a height or a timestamp that are read.
const NUMBER_BYTES: usize = 32;

fn tool_name(program: &Path) -> String {
    program.file_name().map_or_else(
        || program.display().to_string(),
        |n| n.to_string_lossy().into_owned(),
    )
}

enum Stream {
    Out,
    Err,
}

fn drain(
    pipe: Option<impl Read + Send + 'static>,
    stream: Stream,
    done: mpsc::Sender<(Stream, io::Result<Vec<u8>>)>,
) {
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let read = match pipe {
            Some(mut pipe) => pipe.read_to_end(&mut bytes).map(|_| bytes),
            None => Ok(bytes),
        };
        let _ = done.send((stream, read));
    });
}

struct Captured {
    status: ExitStatus,
    stdout: Vec<u8>,
    stderr: Vec<u8>,
}

/// Waits for both pipes to close and the child to exit, all before `until`.
fn capture(child: &mut Child, until: Instant, tool: &str) -> Result<Captured, ProbeError> {
    let io_error = |e: io::Error| ProbeError::Io {
        tool: tool.to_owned(),
        cause: e.to_string(),
    };
    let timed_out = || ProbeError::TimedOut {
        tool: tool.to_owned(),
    };
    let (done, drained) = mpsc::channel();
    drain(child.stdout.take(), Stream::Out, done.clone());
    drain(child.stderr.take(), Stream::Err, done);
    let mut stdout = Vec::new();
    let mut stderr = Vec::new();
    for _ in 0..2 {
        let left = until.saturating_duration_since(Instant::now());
        match drained.recv_timeout(left).map_err(|_| timed_out())? {
            (Stream::Out, read) => stdout = read.map_err(io_error)?,
            (Stream::Err, read) => stderr = read.map_err(io_error)?,
        }
    }
    loop {
        if let Some(status) = child.try_wait().map_err(io_error)? {
            return Ok(Captured {
                status,
                stdout,
                stderr,
            });
        }
        if Instant::now() >= until {
            return Err(timed_out());
        }
        thread::sleep(Duration::from_millis(5));
    }
}

fn run_within(program: &Path, args: &[&str], deadline: Duration) -> Result<String, ProbeError> {
    let tool = tool_name(program);
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| ProbeError::Spawn {
            tool: tool.clone(),
            cause: e.to_string(),
        })?;
    let captured = capture(&mut child, Instant::now() + deadline, &tool);
    if captured.is_err() {
        // Both fail only for a child that is already reaped.
        let _ = child.kill();
        let _ = child.wait();
    }
    let Captured {
        status,
        stdout,
        stderr,
    } = captured?;
    let not_utf8 = |_| ProbeError::NotUtf8 { tool: tool.clone() };
    let stdout = String::from_utf8(stdout).map_err(not_utf8)?;
    let stderr = String::from_utf8(stderr).map_err(not_utf8)?;
    if !status.success() {
        let code = status
            .code()
            .unwrap_or_else(|| -status.signal().unwrap_or_default());
        let first = stderr.trim().lines().next().unwrap_or("no error output");
        return Err(ProbeError::Exit {
            stderr: excerpt(first),
            tool,
            code,
        });
    }
    Ok(stdout)
}

/// The standard output of a command that exits 0 within the timeout.
pub fn run(program: &Path, args: &[&str]) -> Result<String, ProbeError> {
    run_within(program, args, TIMEOUT)
}

fn run_json(program: &Path, args: &[&str]) -> Result<JsonValue, ProbeError> {
    let out = run(program, args)?;
    JsonValue::parse(&out).map_err(|error| ProbeError::NotJson {
        tool: tool_name(program),
        error,
    })
}

fn show(tools: &Tools, unit: &str, properties: &[&str]) -> Shown {
    let flags: Vec<String> = properties
        .iter()
        .map(|p| format!("--property={p}"))
        .collect();
    let mut args = vec!["show", unit];
    args.extend(flags.iter().map(String::as_str));
    run(&tools.systemctl, &args).map(|out| parse_show(&out))
}

fn daemon_status(tools: &Tools, daemon: &Daemon) -> UnitStatus {
    let shown = show(
        tools,
        &daemon.unit,
        &["LoadState", "ActiveState", "SubState", "Result"],
    );
    UnitStatus {
        unit: daemon.unit.clone(),
        service: daemon.service.clone(),
        reason: daemon_reason(&shown),
        shown,
    }
}

fn check_status(tools: &Tools, check: &Check) -> CheckStatus {
    // The timer first: a trigger between the two reads must not look like a failed one.
    let timer = show(tools, &check.timer, &["LoadState", "ActiveState"]);
    let trigger = run(
        &tools.busctl,
        &[
            "--json=short",
            "get-property",
            "org.freedesktop.systemd1",
            &unit_path(&check.timer),
            "org.freedesktop.systemd1.Timer",
            "LastTriggerUSecMonotonic",
        ],
    )
    .and_then(|reply| parse_trigger(&reply));
    let shown = show(
        tools,
        &check.service,
        &[
            "LoadState",
            "ActiveState",
            "SubState",
            "Job",
            "Result",
            "InactiveEnterTimestampMonotonic",
            "ConditionResult",
            "ConditionTimestampMonotonic",
        ],
    );
    CheckStatus {
        unit: check.service.clone(),
        timer: check.timer.clone(),
        verdict: check_verdict(&timer, &trigger, &shown),
        last_trigger_monotonic: trigger.ok(),
        shown,
    }
}

fn error_details(error: &ProbeError) -> Details {
    vec![("error".to_owned(), string(error.to_string()))]
}

fn bitcoind_details(cli: &Path) -> Details {
    run_json(cli, &["getblockchaininfo"])
        .and_then(|info| bitcoind_chain(&info))
        .unwrap_or_else(|e| error_details(&e))
}

/// The body's first bytes, once a response holds all of them that will be read.
fn body(response: &[u8]) -> Option<(&str, &[u8], Option<usize>)> {
    let end = response.windows(4).position(|w| w == b"\r\n\r\n")?;
    let head = std::str::from_utf8(&response[..end]).ok()?;
    let length = head.lines().skip(1).find_map(|line| {
        let (name, value) = line.split_once(':')?;
        name.eq_ignore_ascii_case("content-length")
            .then(|| value.trim().parse().ok())?
    });
    Some((head, &response[end + 4..], length))
}

fn complete(response: &[u8]) -> bool {
    body(response).is_some_and(|(_, body, length)| {
        length.is_some_and(|length: usize| body.len() >= length.min(NUMBER_BYTES))
    })
}

fn height(response: &[u8]) -> Result<u64, HttpFailure> {
    let (head, body, length) = body(response).ok_or(HttpFailure::Malformed)?;
    let line = head.lines().next().unwrap_or_default();
    let mut words = line.split_ascii_whitespace();
    if !words.next().is_some_and(|v| v.starts_with("HTTP/1.")) {
        return Err(HttpFailure::Malformed);
    }
    if words.next() != Some("200") {
        return Err(HttpFailure::Status(excerpt(line)));
    }
    let wanted = length.map_or(NUMBER_BYTES, |l| l.min(NUMBER_BYTES));
    if length.is_some() && body.len() < wanted {
        return Err(HttpFailure::Truncated);
    }
    let text = String::from_utf8_lossy(&body[..body.len().min(wanted)]);
    text.trim()
        .parse()
        .map_err(|_| HttpFailure::NotAHeight(text.into_owned()))
}

fn exchange_failure(error: &io::Error) -> HttpFailure {
    match error.kind() {
        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => HttpFailure::TimedOut,
        kind => HttpFailure::Exchange(kind, error.to_string()),
    }
}

fn connect(authority: &str, deadline: Duration) -> Result<TcpStream, HttpFailure> {
    let addresses = authority
        .to_socket_addrs()
        .map_err(|e| HttpFailure::Resolve(e.to_string()))?;
    let mut failure = HttpFailure::Resolve("no address".to_owned());
    for address in addresses {
        match TcpStream::connect_timeout(&address, deadline) {
            Ok(stream) => return Ok(stream),
            Err(e) if e.kind() == io::ErrorKind::TimedOut => failure = HttpFailure::TimedOut,
            Err(e) => failure = HttpFailure::Connect(e.kind(), e.to_string()),
        }
    }
    Err(failure)
}

/// An HTTP/1.0 GET straight to the host, so no proxy applies and no body is chunked.
fn fetch_height(url: &str, deadline: Duration) -> Result<u64, HttpFailure> {
    let rest = url.strip_prefix("http://").ok_or(HttpFailure::BadUrl)?;
    let (authority, base) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let mut stream = connect(authority, deadline)?;
    let until = Instant::now() + deadline;
    stream
        .set_write_timeout(Some(deadline))
        .map_err(|e| exchange_failure(&e))?;
    let request = format!(
        "GET {base}/blocks/tip/height HTTP/1.0\r\nHost: {authority}\r\nConnection: close\r\n\r\n"
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|e| exchange_failure(&e))?;
    let mut response = Vec::new();
    let mut chunk = [0; 1024];
    while !complete(&response) && response.len() < MAX_RESPONSE {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(HttpFailure::TimedOut);
        }
        stream
            .set_read_timeout(Some(left))
            .map_err(|e| exchange_failure(&e))?;
        match stream.read(&mut chunk) {
            Ok(0) => break,
            Ok(read) => response.extend_from_slice(&chunk[..read]),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(exchange_failure(&e)),
        }
    }
    height(&response)
}

fn esplora_within(url: &str, deadline: Duration) -> Result<u64, ProbeError> {
    fetch_height(url, deadline).map_err(|failure| ProbeError::Http {
        url: url.to_owned(),
        failure,
    })
}

fn esplora_details(url: &str) -> Details {
    match esplora_within(url, TIMEOUT) {
        Ok(tip) => vec![("tip_height".to_owned(), JsonValue::Int(tip.into()))],
        Err(e) => error_details(&e),
    }
}

fn update_time(path: &Path) -> Result<i64, ProbeError> {
    let error = |cause: String| ProbeError::UpdateTime {
        path: path.to_owned(),
        cause,
    };
    let mut text = String::new();
    File::open(path)
        .and_then(|file| file.take(NUMBER_BYTES as u64).read_to_string(&mut text))
        .map_err(|e| {
            let cause = if e.kind() == io::ErrorKind::NotFound {
                "no snapshot yet (initial sync in progress)".to_owned()
            } else {
                e.to_string()
            };
            error(cause)
        })?;
    text.trim()
        .parse()
        .map_err(|_| error(format!("not a timestamp: {text:?}")))
}

fn read_stats_file(
    path: &Path,
    project: fn(&JsonValue) -> Result<JsonValue, &'static str>,
) -> Option<JsonValue> {
    let mut text = String::new();
    match File::open(path).and_then(|file| file.take(MAX_STATUS_FILE).read_to_string(&mut text)) {
        Ok(_) => Some(match JsonValue::parse(&text) {
            Ok(doc) => project(&doc).unwrap_or_else(|field| {
                object([(
                    "error",
                    string(excerpt(&format!(
                        "{}: missing or invalid field {field:?}",
                        path.display()
                    ))),
                )])
            }),
            Err(e) => object([(
                "error",
                string(excerpt(&format!("{}: {e}", path.display()))),
            )]),
        }),
        // Omit only on NotFound (older RGS binaries, feature disabled, or before the first snapshot).
        Err(e) if e.kind() == io::ErrorKind::NotFound => None,
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => Some(object([(
            "error",
            string("permission denied (run as root)"),
        )])),
        Err(e) => Some(object([(
            "error",
            string(excerpt(&format!("{}: {e}", path.display()))),
        )])),
    }
}

fn snapshot_stats_details(path: &Path) -> Option<JsonValue> {
    read_stats_file(path, rgs_snapshot_stats)
}

fn utxo_check_stats_details(path: &Path) -> Option<JsonValue> {
    read_stats_file(path, rgs_utxo_check_stats)
}

fn rgs_details(
    path: &Path,
    snapshot_stats: Option<&Path>,
    utxo_check_stats: Option<&Path>,
    now: i64,
) -> Details {
    let mut facts = match update_time(path) {
        Ok(updated) => vec![
            ("update_time".to_owned(), JsonValue::Int(updated.into())),
            (
                "age_seconds".to_owned(),
                JsonValue::Int(i128::from(now) - i128::from(updated)),
            ),
        ],
        Err(e) => error_details(&e),
    };
    if let Some(stats) = snapshot_stats.and_then(snapshot_stats_details) {
        facts.push(("snapshot_stats".to_owned(), stats));
    }
    if let Some(utxo_stats) = utxo_check_stats.and_then(utxo_check_stats_details) {
        facts.push(("utxo_check_stats".to_owned(), utxo_stats));
    }
    facts
}

fn vss_details(pgbackrest: Option<&Path>) -> Details {
    let backup = pgbackrest.map_or(JsonValue::Null, |tool| {
        run_json(tool, &["info", "--output=json"])
            .and_then(|info| last_backup(&info))
            .unwrap_or_else(|e| error_value(&e))
    });
    vec![("backup".to_owned(), backup)]
}

fn ldk_details(cli: &Path, funding_coins: bool) -> Details {
    let call = |command: &str, project: fn(&JsonValue) -> Result<JsonValue, ProbeError>| {
        run_json(cli, &[command])
            .and_then(|reply| project(&reply))
            .unwrap_or_else(|e| error_value(&e))
    };
    let mut facts = vec![
        ("node".to_owned(), call("get-node-info", ldk_node)),
        ("channels".to_owned(), call("list-channels", ldk_channels)),
        ("balances".to_owned(), call("get-balances", ldk_balances)),
    ];
    if funding_coins {
        facts.push((
            "funding_coins".to_owned(),
            call("get-funding-coins", ldk_funding_coins),
        ));
    }
    facts
}

pub(crate) fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_secs()).ok())
        .unwrap_or_default()
}

fn utxo_pool_details(
    path: &Path,
    interval_secs: Option<u64>,
    skipped: bool,
    now: i64,
) -> JsonValue {
    if skipped {
        return object([
            ("skipped", JsonValue::Bool(true)),
            (
                "reason",
                string(
                    "unit condition not met (utxo-split.macaroon or tls.crt absent; check first-boot startup, .utxo-split-revoked, or root-name collision)",
                ),
            ),
        ]);
    }
    let mut text = String::new();
    match File::open(path).and_then(|file| file.take(MAX_STATUS_FILE).read_to_string(&mut text)) {
        Ok(_) => match JsonValue::parse(&text) {
            Ok(doc) => {
                ldk_utxo_pool_status(&doc, now, interval_secs).unwrap_or_else(|e| error_value(&e))
            }
            Err(e) => object([(
                "error",
                string(excerpt(&format!("{}: {e}", path.display()))),
            )]),
        },
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
            object([("error", string("permission denied (run as root)"))])
        }
        Err(e) => object([(
            "error",
            string(excerpt(&format!("{}: {e}", path.display()))),
        )]),
    }
}

fn utxo_pool_check_skipped(network: &str, checks: &[CheckStatus]) -> bool {
    let unit = format!("tender-stack-utxo-pool-{network}.service");
    checks
        .iter()
        .find(|c| c.unit == unit)
        .is_some_and(|c| c.verdict.is_skipped())
}

fn details(kind: &Kind) -> Details {
    match kind {
        Kind::Bitcoind { cli } => bitcoind_details(cli),
        Kind::Esplora { url } => esplora_details(url),
        Kind::Rgs {
            update_time,
            snapshot_stats,
            utxo_check_stats,
            ..
        } => rgs_details(
            update_time,
            snapshot_stats.as_deref(),
            utxo_check_stats.as_deref(),
            unix_now(),
        ),
        Kind::VssServer { pgbackrest } => vss_details(pgbackrest.as_deref()),
        Kind::LdkServer {
            cli, funding_coins, ..
        } => ldk_details(cli, *funding_coins),
        Kind::Other(_) => Vec::new(),
    }
}

/// The result of the freshness check of `network`'s rgs, null where there is none to read.
fn freshness_result(network: &str, checks: &[CheckStatus]) -> JsonValue {
    let unit = format!("rgs-{network}-freshness-check.service");
    checks
        .iter()
        .find(|c| c.unit == unit)
        .and_then(|c| c.shown.as_ref().ok()?.get("Result"))
        .map_or(JsonValue::Null, string)
}

fn services(daemons: &[Daemon], units: &[UnitStatus], checks: &[CheckStatus]) -> Vec<Networks> {
    let mut services: Vec<Networks> = Vec::new();
    for (daemon, status) in daemons.iter().zip(units) {
        let Some(service) = &daemon.service else {
            continue;
        };
        // A stopped service is not asked: its unit state already says so.
        let mut facts = if status.reason.is_none() {
            details(&service.kind)
        } else {
            Vec::new()
        };
        if matches!(service.kind, Kind::Rgs { .. }) {
            facts.push((
                "freshness_result".to_owned(),
                freshness_result(&service.network, checks),
            ));
        }
        if status.reason.is_none()
            && let Kind::LdkServer {
                utxo_pool_status_file: Some(path),
                utxo_pool_interval_secs,
                ..
            } = &service.kind
        {
            let skipped = utxo_pool_check_skipped(&service.network, checks);
            facts.push((
                "utxo_pool".to_owned(),
                utxo_pool_details(path, *utxo_pool_interval_secs, skipped, unix_now()),
            ));
        }
        let entry = (service.network.clone(), facts);
        let name = service.kind.name();
        match services.iter_mut().find(|s| s.kind == name) {
            Some(known) => known.networks.push(entry),
            None => services.push(Networks {
                kind: name.to_owned(),
                networks: vec![entry],
            }),
        }
    }
    services
}

fn wireguard_route_overlaps(
    check: &WireguardCheck,
) -> Result<Vec<crate::routes::RouteOverlap>, ProbeError> {
    let main_routes = run_json(&check.ip, &["-4", "-j", "route", "show"])?;
    let local_routes = run_json(&check.ip, &["-4", "-j", "route", "show", "table", "local"])?;
    classify_overlaps(&check.tunnels, &main_routes, &local_routes)
        .map_err(|cause| ProbeError::RouteTable { cause })
}

pub fn collect(manifest: &Manifest) -> Report {
    let tools = &manifest.tools;
    let units: Vec<UnitStatus> = manifest
        .daemons
        .iter()
        .map(|d| daemon_status(tools, d))
        .collect();
    let checks: Vec<CheckStatus> = manifest
        .checks
        .iter()
        .map(|c| check_status(tools, c))
        .collect();
    let services = services(&manifest.daemons, &units, &checks);
    let wireguard_routes = manifest.wireguard.as_ref().map(wireguard_route_overlaps);
    Report {
        units,
        checks,
        services,
        wireguard_routes,
    }
}

#[cfg(test)]
mod tests;
