//! Spec: specs/deployment-and-bootstrap.md: the pure core: what the host's answers mean and how the report is written.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::{self, Write as _};
use std::io;
use std::path::PathBuf;

use tender_stack_core::json::{Json, JsonValue, ParseError};
use tender_stack_core::keyword_enum;

use crate::manifest::{Kind, Service};
use crate::routes::{RouteOverlap, RouteParseError};

/// Seconds a command or a request may take.
pub const TIMEOUT_SECS: u64 = 5;
/// Maximum allowed block height difference between a service and local bitcoind.
pub const MAX_TIP_LAG: u64 = 1;
/// Default RGS snapshot freshness threshold when a manifest omits `max_age_secs`.
pub const DEFAULT_RGS_MAX_AGE_SECS: u64 = 14_400;
/// Characters of another program's words kept in a message.
const EXCERPT: usize = 200;

pub fn excerpt(text: &str) -> String {
    text.chars().take(EXCERPT).collect()
}

/// Why the Esplora tip height could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HttpFailure {
    /// Not `http://host:port`.
    BadUrl,
    Resolve(String),
    Connect(io::ErrorKind, String),
    Exchange(io::ErrorKind, String),
    TimedOut,
    Status(String),
    Malformed,
    Truncated,
    NotAHeight(String),
}

/// Why a fact or a unit's state could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProbeError {
    Spawn {
        tool: String,
        cause: String,
    },
    Io {
        tool: String,
        cause: String,
    },
    TimedOut {
        tool: String,
    },
    /// `code` is the negated signal number for a killed process.
    Exit {
        tool: String,
        code: i32,
        stderr: String,
    },
    NotUtf8 {
        tool: String,
    },
    NotJson {
        tool: String,
        error: ParseError,
    },
    BusctlReply {
        reply: String,
    },
    MissingField,
    Http {
        url: String,
        failure: HttpFailure,
    },
    UpdateTime {
        path: PathBuf,
        cause: String,
    },
    RouteTable {
        cause: RouteParseError,
    },
}

impl fmt::Display for HttpFailure {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::BadUrl => f.write_str("not an http://host:port URL"),
            Self::Resolve(cause) => write!(f, "cannot resolve: {cause}"),
            Self::Connect(_, cause) => write!(f, "cannot connect: {cause}"),
            Self::Exchange(_, cause) => f.write_str(cause),
            Self::TimedOut => write!(f, "no answer in {TIMEOUT_SECS} s"),
            Self::Status(line) => f.write_str(line),
            Self::Malformed => f.write_str("not an HTTP response"),
            Self::Truncated => f.write_str("response cut short"),
            Self::NotAHeight(body) => write!(f, "not a height: {body:?}"),
        }
    }
}

impl fmt::Display for ProbeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Spawn { tool, cause } | Self::Io { tool, cause } => write!(f, "{tool}: {cause}"),
            Self::TimedOut { tool } => write!(f, "{tool}: no answer in {TIMEOUT_SECS} s"),
            Self::Exit { tool, code, stderr } => write!(f, "{tool}: exit {code}: {stderr}"),
            Self::NotUtf8 { tool } => write!(f, "{tool}: output is not UTF-8"),
            Self::NotJson { tool, .. } => write!(f, "{tool}: output is not JSON"),
            Self::BusctlReply { reply } => write!(f, "unexpected busctl reply: {reply}"),
            Self::MissingField => f.write_str("output lacks an expected field"),
            Self::Http { url, failure } => f.write_str(&excerpt(&format!("{url}: {failure}"))),
            Self::UpdateTime { path, cause } => {
                f.write_str(&excerpt(&format!("{}: {cause}", path.display())))
            }
            Self::RouteTable { cause } => f.write_str(&excerpt(&cause.to_string())),
        }
    }
}

impl std::error::Error for ProbeError {}

/// The properties `systemctl show` printed.
pub type Props = BTreeMap<String, String>;
pub type Shown = Result<Props, ProbeError>;

pub fn parse_show(text: &str) -> Props {
    text.lines()
        .filter_map(|line| line.split_once('='))
        .map(|(key, value)| (key.to_owned(), value.to_owned()))
        .collect()
}

/// systemd's D-Bus object path: every byte outside [A-Za-z0-9], and a leading digit, as _xx.
pub fn unit_path(unit: &str) -> String {
    let mut path = String::from("/org/freedesktop/systemd1/unit/");
    for (i, byte) in unit.bytes().enumerate() {
        if byte.is_ascii_alphabetic() || (byte.is_ascii_digit() && i > 0) {
            path.push(char::from(byte));
        } else {
            let _ = write!(path, "_{byte:02x}");
        }
    }
    path
}

/// busctl's `{"type": "t", "data": <microseconds>}`.
pub fn parse_trigger(text: &str) -> Result<u64, ProbeError> {
    JsonValue::parse(text)
        .ok()
        .filter(|reply| reply.get("type").and_then(JsonValue::as_str) == Some("t"))
        .and_then(|reply| reply.get("data").and_then(JsonValue::as_u64))
        .ok_or_else(|| ProbeError::BusctlReply {
            reply: excerpt(text.trim()),
        })
}

keyword_enum!(Reason {
    SystemctlError => "systemctl_error",
    BusctlError => "busctl_error",
    NotLoaded => "not_loaded",
    NotActive => "not_active",
    TimerNotLoaded => "timer_not_loaded",
    TimerNotActive => "timer_not_active",
    Failed => "failed",
    BadResult => "bad_result",
    DependencyFailedTrigger => "dependency_failed_trigger",
});

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CheckVerdict {
    Ok,
    Skipped,
    Unhealthy(Reason),
}

impl CheckVerdict {
    pub fn is_healthy(self) -> bool {
        matches!(self, Self::Ok | Self::Skipped)
    }

    pub fn is_skipped(self) -> bool {
        matches!(self, Self::Skipped)
    }

    pub fn reason(self) -> Option<Reason> {
        match self {
            Self::Unhealthy(reason) => Some(reason),
            Self::Ok | Self::Skipped => None,
        }
    }

    pub fn state_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Skipped => "skipped",
            Self::Unhealthy(_) => "unhealthy",
        }
    }

    pub fn health_label(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Skipped => "skipped",
            Self::Unhealthy(reason) => reason.as_str(),
        }
    }
}

fn prop<'a>(props: &'a Props, key: &str) -> Option<&'a str> {
    props.get(key).map(String::as_str)
}

fn parse_u64_prop(props: &Props, key: &str) -> Option<u64> {
    prop(props, key)
        .filter(|text| !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|text| text.parse::<u64>().ok())
}

/// `None` when healthy.
pub fn daemon_reason(shown: &Shown) -> Option<Reason> {
    let Ok(props) = shown else {
        return Some(Reason::SystemctlError);
    };
    if prop(props, "LoadState") != Some("loaded") {
        return Some(Reason::NotLoaded);
    }
    if prop(props, "ActiveState") != Some("active") {
        return Some(Reason::NotActive);
    }
    None
}

/// A oneshot and its timer: `Ok` or `Skipped` when healthy, `Unhealthy` otherwise.
pub fn check_verdict(
    timer: &Shown,
    trigger: &Result<u64, ProbeError>,
    service: &Shown,
) -> CheckVerdict {
    let (Ok(timer), Ok(service)) = (timer, service) else {
        return CheckVerdict::Unhealthy(Reason::SystemctlError);
    };
    if prop(timer, "LoadState") != Some("loaded") {
        return CheckVerdict::Unhealthy(Reason::TimerNotLoaded);
    }
    if prop(timer, "ActiveState") != Some("active") {
        return CheckVerdict::Unhealthy(Reason::TimerNotActive);
    }
    let Ok(trigger) = *trigger else {
        return CheckVerdict::Unhealthy(Reason::BusctlError);
    };
    if prop(service, "LoadState") != Some("loaded") {
        return CheckVerdict::Unhealthy(Reason::NotLoaded);
    }
    // Evaluate condition skip before failed/result: a ConditionPathExists skip leaves prior failure state intact, and ts > 0 excludes never-evaluated units.
    if prop(service, "ConditionResult") == Some("no")
        && parse_u64_prop(service, "ConditionTimestampMonotonic")
            .is_some_and(|ts| ts > 0 && ts >= trigger)
    {
        return CheckVerdict::Skipped;
    }
    let active = prop(service, "ActiveState");
    if active == Some("failed") {
        return CheckVerdict::Unhealthy(Reason::Failed);
    }
    if !matches!(prop(service, "Result"), Some("success" | "")) {
        return CheckVerdict::Unhealthy(Reason::BadResult);
    }
    if active == Some("inactive") && matches!(prop(service, "Job"), None | Some("" | "0")) {
        let Some(entered) = parse_u64_prop(service, "InactiveEnterTimestampMonotonic") else {
            return CheckVerdict::Unhealthy(Reason::SystemctlError);
        };
        // A trigger whose job failed on a dependency leaves the service as it was.
        if trigger > 0 && trigger > entered {
            return CheckVerdict::Unhealthy(Reason::DependencyFailedTrigger);
        }
    }
    CheckVerdict::Ok
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnitStatus {
    pub unit: String,
    /// `None` for a helper unit.
    pub service: Option<Service>,
    pub reason: Option<Reason>,
    pub shown: Shown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CheckStatus {
    pub unit: String,
    pub timer: String,
    pub verdict: CheckVerdict,
    pub last_trigger_monotonic: Option<u64>,
    pub shown: Shown,
}

/// The facts read from one service, in the order they are written.
pub type Details = Vec<(String, JsonValue)>;

#[derive(Debug, Clone, PartialEq)]
pub struct Networks {
    pub kind: String,
    pub networks: Vec<(String, Details)>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Report {
    pub units: Vec<UnitStatus>,
    pub checks: Vec<CheckStatus>,
    pub services: Vec<Networks>,
    pub wireguard_routes: Option<Result<Vec<RouteOverlap>, ProbeError>>,
}

/// Why a host is not yet operationally ready.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReadinessIssue {
    UnitUnhealthy {
        unit: String,
        reason: Reason,
    },
    CheckUnhealthy {
        unit: String,
        reason: Reason,
    },
    ProbeError {
        service: String,
        network: String,
        probe: Option<String>,
        error: String,
    },
    BitcoindIbd {
        network: String,
        blocks: u64,
        headers: u64,
    },
    BitcoindSyncing {
        network: String,
        blocks: u64,
        headers: u64,
    },
    EsploraSyncing {
        network: String,
        tip_height: u64,
        bitcoind_height: u64,
    },
    RgsSnapshotStale {
        network: String,
        age_seconds: i128,
        max_age_seconds: u64,
    },
    LdkServerSyncing {
        network: String,
        best_block_height: u64,
        bitcoind_height: u64,
    },
    MissingFact {
        service: String,
        network: String,
        fact: &'static str,
    },
}

fn tip_relation(service_height: u64, bitcoind_height: u64) -> &'static str {
    if service_height < bitcoind_height {
        "lags"
    } else {
        "is ahead of"
    }
}

impl ReadinessIssue {
    pub fn code(&self) -> &'static str {
        match self {
            Self::UnitUnhealthy { .. } => "unit_unhealthy",
            Self::CheckUnhealthy { .. } => "check_unhealthy",
            Self::ProbeError { .. } => "probe_error",
            Self::BitcoindIbd { .. } => "bitcoind_ibd",
            Self::BitcoindSyncing { .. } => "bitcoind_syncing",
            Self::EsploraSyncing { .. } => "esplora_syncing",
            Self::RgsSnapshotStale { .. } => "rgs_snapshot_stale",
            Self::LdkServerSyncing { .. } => "ldk_server_syncing",
            Self::MissingFact { .. } => "missing_fact",
        }
    }

    pub fn subject(&self) -> String {
        match self {
            Self::UnitUnhealthy { unit, .. } | Self::CheckUnhealthy { unit, .. } => unit.clone(),
            Self::ProbeError {
                service, network, ..
            }
            | Self::MissingFact {
                service, network, ..
            } => format!("{service} {network}"),
            Self::BitcoindIbd { network, .. } | Self::BitcoindSyncing { network, .. } => {
                format!("bitcoind {network}")
            }
            Self::EsploraSyncing { network, .. } => format!("esplora {network}"),
            Self::RgsSnapshotStale { network, .. } => format!("rgs {network}"),
            Self::LdkServerSyncing { network, .. } => format!("ldk-server {network}"),
        }
    }

    pub fn detail(&self) -> String {
        match self {
            Self::UnitUnhealthy { reason, .. } => format!("unit is {}", reason.as_str()),
            Self::CheckUnhealthy { reason, .. } => format!("check is {}", reason.as_str()),
            Self::ProbeError {
                probe: Some(probe),
                error,
                ..
            } => format!("{probe}: {error}"),
            Self::ProbeError {
                probe: None, error, ..
            } => error.clone(),
            Self::BitcoindIbd {
                blocks, headers, ..
            } => format!("initial block download in progress (blocks {blocks}/{headers})"),
            Self::BitcoindSyncing {
                blocks, headers, ..
            } => format!("syncing blocks ({blocks}/{headers})"),
            Self::EsploraSyncing {
                tip_height,
                bitcoind_height,
                ..
            } => format!(
                "tip height {tip_height} {} bitcoind {bitcoind_height} (max lag {MAX_TIP_LAG})",
                tip_relation(*tip_height, *bitcoind_height)
            ),
            Self::RgsSnapshotStale {
                network,
                age_seconds,
                max_age_seconds,
            } => format!(
                "snapshot age {age_seconds}s exceeds max_age {max_age_seconds}s (check rgs-{network}.service logs)"
            ),
            Self::LdkServerSyncing {
                best_block_height,
                bitcoind_height,
                ..
            } => format!(
                "best block height {best_block_height} {} bitcoind {bitcoind_height} (max lag {MAX_TIP_LAG})",
                tip_relation(*best_block_height, *bitcoind_height)
            ),
            Self::MissingFact { fact, .. } => format!("missing expected fact {fact}"),
        }
    }

    fn to_json(&self) -> JsonValue {
        object([
            ("subject", string(self.subject())),
            ("code", string(self.code())),
            ("detail", string(self.detail())),
        ])
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Readiness {
    pub issues: Vec<ReadinessIssue>,
}

impl Readiness {
    pub fn is_ready(&self) -> bool {
        self.issues.is_empty()
    }
}

fn detail<'a>(details: &'a Details, key: &str) -> Option<&'a JsonValue> {
    details.iter().find(|(k, _)| k == key).map(|(_, v)| v)
}

fn detail_error(details: &Details) -> Option<&str> {
    detail(details, "error").and_then(JsonValue::as_str)
}

fn nested_error(value: &JsonValue) -> Option<&str> {
    value.get("error").and_then(JsonValue::as_str)
}

fn as_i128(value: &JsonValue) -> Option<i128> {
    match value {
        JsonValue::Int(n) => Some(*n),
        _ => None,
    }
}

impl Report {
    pub fn healthy(&self) -> bool {
        self.units.iter().all(|u| u.reason.is_none())
            && self.checks.iter().all(|c| c.verdict.is_healthy())
    }

    pub fn readiness(&self) -> Readiness {
        let mut issues = Vec::new();
        let mut unhealthy_services: BTreeSet<(&str, &str)> = BTreeSet::new();
        let mut rgs_max_age: BTreeMap<&str, u64> = BTreeMap::new();

        for u in &self.units {
            if let Some(service) = &u.service {
                if let Kind::Rgs {
                    max_age_secs: Some(max),
                    ..
                } = service.kind
                {
                    rgs_max_age.insert(service.network.as_str(), max);
                }
                if u.reason.is_some() {
                    unhealthy_services.insert((service.kind.name(), service.network.as_str()));
                }
            }
            if let Some(reason) = u.reason {
                issues.push(ReadinessIssue::UnitUnhealthy {
                    unit: u.unit.clone(),
                    reason,
                });
            }
        }

        for c in &self.checks {
            if let Some(reason) = c.verdict.reason() {
                issues.push(ReadinessIssue::CheckUnhealthy {
                    unit: c.unit.clone(),
                    reason,
                });
            }
        }

        let mut bitcoind_heights: BTreeMap<&str, u64> = BTreeMap::new();
        for group in &self.services {
            if group.kind != "bitcoind" {
                continue;
            }
            for (network, details) in &group.networks {
                if unhealthy_services.contains(&("bitcoind", network.as_str())) {
                    continue;
                }
                if let Some(blocks) = detail(details, "blocks").and_then(JsonValue::as_u64) {
                    bitcoind_heights.insert(network.as_str(), blocks);
                }
            }
        }

        for group in &self.services {
            for (network, details) in &group.networks {
                if unhealthy_services.contains(&(group.kind.as_str(), network.as_str())) {
                    continue;
                }
                match group.kind.as_str() {
                    "bitcoind" => check_bitcoind_ready(network, details, &mut issues),
                    "esplora" => {
                        check_esplora_ready(
                            network,
                            details,
                            bitcoind_heights.get(network.as_str()).copied(),
                            &mut issues,
                        );
                    }
                    "rgs" => {
                        let max_age = rgs_max_age
                            .get(network.as_str())
                            .copied()
                            .unwrap_or(DEFAULT_RGS_MAX_AGE_SECS);
                        check_rgs_ready(network, details, max_age, &mut issues);
                    }
                    "ldk-server" => {
                        check_ldk_server_ready(
                            network,
                            details,
                            bitcoind_heights.get(network.as_str()).copied(),
                            &mut issues,
                        );
                    }
                    "vss-server" => check_vss_ready(network, details, &mut issues),
                    other => check_generic_probe_errors(other, network, details, &mut issues),
                }
            }
        }

        Readiness { issues }
    }

    pub fn ready(&self) -> bool {
        self.readiness().is_ready()
    }
}

fn check_bitcoind_ready(network: &str, details: &Details, issues: &mut Vec<ReadinessIssue>) {
    if let Some(error) = detail_error(details) {
        issues.push(ReadinessIssue::ProbeError {
            service: "bitcoind".to_owned(),
            network: network.to_owned(),
            probe: None,
            error: error.to_owned(),
        });
        return;
    }
    let blocks = detail(details, "blocks").and_then(JsonValue::as_u64);
    let headers = detail(details, "headers").and_then(JsonValue::as_u64);
    let ibd = detail(details, "initial_block_download").and_then(JsonValue::as_bool);
    match (blocks, headers, ibd) {
        (Some(blocks), Some(headers), Some(true)) => {
            issues.push(ReadinessIssue::BitcoindIbd {
                network: network.to_owned(),
                blocks,
                headers,
            });
        }
        (Some(blocks), Some(headers), Some(false)) if blocks != headers => {
            issues.push(ReadinessIssue::BitcoindSyncing {
                network: network.to_owned(),
                blocks,
                headers,
            });
        }
        (Some(_), Some(_), Some(false)) => {}
        _ => {
            if blocks.is_none() {
                issues.push(ReadinessIssue::MissingFact {
                    service: "bitcoind".to_owned(),
                    network: network.to_owned(),
                    fact: "blocks",
                });
            }
            if headers.is_none() {
                issues.push(ReadinessIssue::MissingFact {
                    service: "bitcoind".to_owned(),
                    network: network.to_owned(),
                    fact: "headers",
                });
            }
            if ibd.is_none() {
                issues.push(ReadinessIssue::MissingFact {
                    service: "bitcoind".to_owned(),
                    network: network.to_owned(),
                    fact: "initial_block_download",
                });
            }
        }
    }
}

fn check_esplora_ready(
    network: &str,
    details: &Details,
    bitcoind_height: Option<u64>,
    issues: &mut Vec<ReadinessIssue>,
) {
    if let Some(error) = detail_error(details) {
        issues.push(ReadinessIssue::ProbeError {
            service: "esplora".to_owned(),
            network: network.to_owned(),
            probe: None,
            error: error.to_owned(),
        });
        return;
    }
    let Some(tip_height) = detail(details, "tip_height").and_then(JsonValue::as_u64) else {
        issues.push(ReadinessIssue::MissingFact {
            service: "esplora".to_owned(),
            network: network.to_owned(),
            fact: "tip_height",
        });
        return;
    };
    if let Some(bitcoind_height) = bitcoind_height
        && tip_height.abs_diff(bitcoind_height) > MAX_TIP_LAG
    {
        issues.push(ReadinessIssue::EsploraSyncing {
            network: network.to_owned(),
            tip_height,
            bitcoind_height,
        });
    }
}

fn check_rgs_ready(
    network: &str,
    details: &Details,
    max_age_seconds: u64,
    issues: &mut Vec<ReadinessIssue>,
) {
    if let Some(error) = detail_error(details) {
        issues.push(ReadinessIssue::ProbeError {
            service: "rgs".to_owned(),
            network: network.to_owned(),
            probe: None,
            error: error.to_owned(),
        });
        return;
    }
    let update_time = detail(details, "update_time").and_then(as_i128);
    let age_seconds = detail(details, "age_seconds").and_then(as_i128);
    if update_time.is_none() {
        issues.push(ReadinessIssue::MissingFact {
            service: "rgs".to_owned(),
            network: network.to_owned(),
            fact: "update_time",
        });
    }
    match age_seconds {
        None => issues.push(ReadinessIssue::MissingFact {
            service: "rgs".to_owned(),
            network: network.to_owned(),
            fact: "age_seconds",
        }),
        Some(age) if age > i128::from(max_age_seconds) => {
            issues.push(ReadinessIssue::RgsSnapshotStale {
                network: network.to_owned(),
                age_seconds: age,
                max_age_seconds,
            });
        }
        Some(_) => {}
    }
}

fn check_ldk_server_ready(
    network: &str,
    details: &Details,
    bitcoind_height: Option<u64>,
    issues: &mut Vec<ReadinessIssue>,
) {
    if let Some(error) = detail_error(details) {
        issues.push(ReadinessIssue::ProbeError {
            service: "ldk-server".to_owned(),
            network: network.to_owned(),
            probe: None,
            error: error.to_owned(),
        });
        return;
    }
    let mut node_failed = false;
    for (key, value) in details {
        if let Some(error) = nested_error(value) {
            if key == "node" {
                node_failed = true;
            }
            issues.push(ReadinessIssue::ProbeError {
                service: "ldk-server".to_owned(),
                network: network.to_owned(),
                probe: Some(key.clone()),
                error: error.to_owned(),
            });
        }
    }
    if node_failed {
        return;
    }
    let best_block_height = detail(details, "node")
        .and_then(|node| node.get("best_block_height"))
        .and_then(JsonValue::as_u64);
    let Some(best_block_height) = best_block_height else {
        issues.push(ReadinessIssue::MissingFact {
            service: "ldk-server".to_owned(),
            network: network.to_owned(),
            fact: "node.best_block_height",
        });
        return;
    };
    if let Some(bitcoind_height) = bitcoind_height
        && best_block_height.abs_diff(bitcoind_height) > MAX_TIP_LAG
    {
        issues.push(ReadinessIssue::LdkServerSyncing {
            network: network.to_owned(),
            best_block_height,
            bitcoind_height,
        });
    }
}

fn check_vss_ready(network: &str, details: &Details, issues: &mut Vec<ReadinessIssue>) {
    if let Some(error) = detail_error(details) {
        issues.push(ReadinessIssue::ProbeError {
            service: "vss-server".to_owned(),
            network: network.to_owned(),
            probe: None,
            error: error.to_owned(),
        });
        return;
    }
    if let Some(error) = detail(details, "backup").and_then(nested_error) {
        issues.push(ReadinessIssue::ProbeError {
            service: "vss-server".to_owned(),
            network: network.to_owned(),
            probe: Some("backup".to_owned()),
            error: error.to_owned(),
        });
    }
}

fn check_generic_probe_errors(
    service: &str,
    network: &str,
    details: &Details,
    issues: &mut Vec<ReadinessIssue>,
) {
    if let Some(error) = detail_error(details) {
        issues.push(ReadinessIssue::ProbeError {
            service: service.to_owned(),
            network: network.to_owned(),
            probe: None,
            error: error.to_owned(),
        });
        return;
    }
    for (key, value) in details {
        if let Some(error) = nested_error(value) {
            issues.push(ReadinessIssue::ProbeError {
                service: service.to_owned(),
                network: network.to_owned(),
                probe: Some(key.clone()),
                error: error.to_owned(),
            });
        }
    }
}

pub fn object<const N: usize>(members: [(&str, JsonValue); N]) -> JsonValue {
    JsonValue::Object(members.map(|(k, v)| (k.to_owned(), v)).into())
}

pub fn string(text: impl Into<String>) -> JsonValue {
    JsonValue::Str(text.into())
}

pub fn error_value(error: &ProbeError) -> JsonValue {
    object([("error", string(error.to_string()))])
}

fn field(value: &JsonValue, key: &str) -> Result<JsonValue, ProbeError> {
    value.get(key).cloned().ok_or(ProbeError::MissingField)
}

/// `pgbackrest info --output=json`: the first stanza's status and latest backup.
pub fn last_backup(info: &JsonValue) -> Result<JsonValue, ProbeError> {
    let cluster = info
        .as_array()
        .and_then(<[_]>::first)
        .ok_or(ProbeError::MissingField)?;
    let backups = cluster
        .get("backup")
        .and_then(JsonValue::as_array)
        .ok_or(ProbeError::MissingField)?;
    let status = field(cluster, "status")?;
    let last = match backups.last() {
        None => JsonValue::Null,
        Some(latest) => object([
            ("label", field(latest, "label")?),
            ("type", field(latest, "type")?),
            ("stopped", field(&field(latest, "timestamp")?, "stop")?),
        ]),
    };
    Ok(object([
        ("status_code", field(&status, "code")?),
        ("status", field(&status, "message")?),
        ("last", last),
    ]))
}

pub fn bitcoind_chain(info: &JsonValue) -> Result<Details, ProbeError> {
    Ok(vec![
        ("chain".to_owned(), field(info, "chain")?),
        ("blocks".to_owned(), field(info, "blocks")?),
        ("headers".to_owned(), field(info, "headers")?),
        (
            "initial_block_download".to_owned(),
            field(info, "initialblockdownload")?,
        ),
    ])
}

pub fn ldk_node(info: &JsonValue) -> Result<JsonValue, ProbeError> {
    Ok(object([
        ("node_id", field(info, "node_id")?),
        (
            "best_block_height",
            field(&field(info, "current_best_block")?, "height")?,
        ),
    ]))
}

pub fn ldk_channels(info: &JsonValue) -> Result<JsonValue, ProbeError> {
    let channels = info
        .get("channels")
        .and_then(JsonValue::as_array)
        .ok_or(ProbeError::MissingField)?;
    Ok(object([("count", JsonValue::Int(channels.len() as i128))]))
}

pub fn ldk_balances(info: &JsonValue) -> Result<JsonValue, ProbeError> {
    [
        "total_onchain_balance_sats",
        "spendable_onchain_balance_sats",
        "total_anchor_channels_reserve_sats",
        "total_lightning_balance_sats",
    ]
    .into_iter()
    .map(|key| Ok((key.to_owned(), field(info, key)?)))
    .collect::<Result<_, _>>()
    .map(JsonValue::Object)
}

pub fn ldk_funding_coins(info: &JsonValue) -> Result<JsonValue, ProbeError> {
    let mut members: Vec<(String, JsonValue)> = [
        "confirmed_unlocked_sats",
        "confirmed_unlocked_count",
        "confirmed_unlocked_largest_sats",
        "unconfirmed_change_sats",
        "total_anchor_channels_reserve_sats",
        "active_lsps2_buy_reservations_count",
        "active_lsps2_buy_reservations_sats",
        "onchain_payment_fee_rate_sat_per_kwu",
        "rolling_24h_split_fees_sats",
    ]
    .into_iter()
    .map(|key| Ok((key.to_owned(), field(info, key)?)))
    .collect::<Result<_, _>>()?;
    for key in [
        "pending_self_split_txid",
        "pending_self_split_age_blocks",
        "pending_self_split_age_secs",
        "oldest_signed_unnegotiated_splice_age_secs",
    ] {
        let value = info.get(key).cloned().unwrap_or(JsonValue::Null);
        members.push((key.to_owned(), value));
    }
    Ok(JsonValue::Object(members))
}

fn is_blocked_skip_reason(reason: &str) -> bool {
    matches!(
        reason,
        "ReservePreservationBlocksSplit"
            | "LastConfirmedCoinProtected"
            | "InsufficientOversizedCoins"
            | "FeeRateExceedsCap"
            | "TotalFeeExceedsCap"
            | "DailyFeeBudgetExceeded"
    )
}

/// Projects `last-run.json` written by `tender-stack utxo-pool`, omitting `blocked` when stale.
pub fn ldk_utxo_pool_status(
    info: &JsonValue,
    now: i64,
    interval_secs: Option<u64>,
) -> Result<JsonValue, ProbeError> {
    let ts = info
        .get("timestamp_unix_secs")
        .and_then(JsonValue::as_u64)
        .ok_or(ProbeError::MissingField)?;
    let outcome = info
        .get("outcome")
        .and_then(JsonValue::as_str)
        .ok_or(ProbeError::MissingField)?;
    let dry_run = info
        .get("dry_run")
        .and_then(JsonValue::as_bool)
        .ok_or(ProbeError::MissingField)?;
    let skipped = info
        .get("skipped")
        .and_then(JsonValue::as_bool)
        .ok_or(ProbeError::MissingField)?;
    let skip_reason = match info.get("skip_reason") {
        None | Some(JsonValue::Null) => None,
        Some(JsonValue::Str(s)) => Some(s.as_str()),
        Some(_) => return Err(ProbeError::MissingField),
    };
    let txid = match info.get("txid") {
        None | Some(JsonValue::Null) => JsonValue::Null,
        Some(JsonValue::Str(s)) => string(s),
        Some(_) => return Err(ProbeError::MissingField),
    };
    let max_age_secs = interval_secs.unwrap_or(300).saturating_mul(3).max(900);
    let age_seconds = i128::from(now) - i128::from(ts);
    let stale = age_seconds > i128::from(max_age_secs);
    let blocked = if stale {
        JsonValue::Null
    } else {
        JsonValue::Bool(skipped && skip_reason.is_some_and(is_blocked_skip_reason))
    };

    let mut members = vec![
        ("timestamp_unix_secs".to_owned(), JsonValue::Int(ts.into())),
        ("age_seconds".to_owned(), JsonValue::Int(age_seconds)),
        ("stale".to_owned(), JsonValue::Bool(stale)),
        ("outcome".to_owned(), string(outcome)),
        ("dry_run".to_owned(), JsonValue::Bool(dry_run)),
        ("skipped".to_owned(), JsonValue::Bool(skipped)),
        (
            "skip_reason".to_owned(),
            skip_reason.map_or(JsonValue::Null, string),
        ),
        ("blocked".to_owned(), blocked),
        ("txid".to_owned(), txid),
    ];
    for key in [
        "confirmed_utxos_before",
        "outputs_created",
        "eligible_outputs_created",
        "inputs_consumed",
        "fee_sats",
        "fee_rate_sat_per_kwu",
        "used_last_coin_opt_in",
    ] {
        if let Some(value) = info.get(key) {
            members.push((key.to_owned(), value.clone()));
        }
    }
    Ok(JsonValue::Object(members))
}

/// Projects `symlinks/snapshot_stats.json` written by RGS; returns the first missing or mistyped field name.
pub fn rgs_snapshot_stats(info: &JsonValue) -> Result<JsonValue, &'static str> {
    let bool_field = |key: &'static str| {
        info.get(key)
            .and_then(JsonValue::as_bool)
            .map(JsonValue::Bool)
            .ok_or(key)
    };
    let u64_field = |key: &'static str| {
        info.get(key)
            .and_then(JsonValue::as_u64)
            .map(|n| JsonValue::Int(n.into()))
            .ok_or(key)
    };
    let opt_u64_field = |key: &'static str| match info.get(key) {
        Some(JsonValue::Null) => Ok(JsonValue::Null),
        Some(v) => v.as_u64().map(|n| JsonValue::Int(n.into())).ok_or(key),
        None => Err(key),
    };
    let opt_bool_field = |key: &'static str| match info.get(key) {
        None => Ok(None),
        Some(JsonValue::Bool(b)) => Ok(Some(JsonValue::Bool(*b))),
        Some(_) => Err(key),
    };
    let opt_present_u64_field = |key: &'static str| match info.get(key) {
        None => Ok(None),
        Some(JsonValue::Null) => Ok(Some(JsonValue::Null)),
        Some(v) => v
            .as_u64()
            .map(|n| Some(JsonValue::Int(n.into())))
            .ok_or(key),
    };
    let mut members = vec![
        (
            "reference_timestamp".to_owned(),
            u64_field("reference_timestamp")?,
        ),
        (
            "max_published_reference".to_owned(),
            u64_field("max_published_reference")?,
        ),
        ("update_time".to_owned(), u64_field("update_time")?),
        ("pruning_enabled".to_owned(), bool_field("pruning_enabled")?),
        ("drain_active".to_owned(), bool_field("drain_active")?),
    ];
    if let Some(dual) = opt_bool_field("dual_endpoints")? {
        members.push(("dual_endpoints".to_owned(), dual));
    }
    if let Some(legacy_drain) = opt_present_u64_field("legacy_v2_drain_at")? {
        members.push(("legacy_v2_drain_at".to_owned(), legacy_drain));
    }
    members.extend([
        (
            "candidate_channels".to_owned(),
            u64_field("candidate_channels")?,
        ),
        ("kept_channels".to_owned(), u64_field("kept_channels")?),
        ("max_channels".to_owned(), opt_u64_field("max_channels")?),
        ("candidate_nodes".to_owned(), u64_field("candidate_nodes")?),
        ("kept_nodes".to_owned(), u64_field("kept_nodes")?),
        ("max_nodes".to_owned(), opt_u64_field("max_nodes")?),
        (
            "pinned_nodes_count".to_owned(),
            u64_field("pinned_nodes_count")?,
        ),
        ("pinned_channels".to_owned(), u64_field("pinned_channels")?),
        (
            "entered_channels".to_owned(),
            u64_field("entered_channels")?,
        ),
        (
            "evicted_channels".to_owned(),
            u64_field("evicted_channels")?,
        ),
        ("entered_nodes".to_owned(), u64_field("entered_nodes")?),
        ("evicted_nodes".to_owned(), u64_field("evicted_nodes")?),
        (
            "entered_channels_7d".to_owned(),
            u64_field("entered_channels_7d")?,
        ),
        (
            "evicted_channels_7d".to_owned(),
            u64_field("evicted_channels_7d")?,
        ),
        (
            "entered_nodes_7d".to_owned(),
            u64_field("entered_nodes_7d")?,
        ),
        (
            "evicted_nodes_7d".to_owned(),
            u64_field("evicted_nodes_7d")?,
        ),
    ]);
    Ok(JsonValue::Object(members))
}

/// Projects `symlinks/utxo_check_stats.json` written by RGS; returns the first missing or mistyped field name.
pub fn rgs_utxo_check_stats(info: &JsonValue) -> Result<JsonValue, &'static str> {
    let bool_field = |key: &'static str| {
        info.get(key)
            .and_then(JsonValue::as_bool)
            .map(JsonValue::Bool)
            .ok_or(key)
    };
    let u64_field = |key: &'static str| {
        info.get(key)
            .and_then(JsonValue::as_u64)
            .map(|n| JsonValue::Int(n.into()))
            .ok_or(key)
    };
    let opt_u64_field = |key: &'static str| match info.get(key) {
        Some(JsonValue::Null) => Ok(JsonValue::Null),
        Some(v) => v.as_u64().map(|n| JsonValue::Int(n.into())).ok_or(key),
        None => Err(key),
    };
    Ok(JsonValue::Object(vec![
        (
            "reference_timestamp".to_owned(),
            u64_field("reference_timestamp")?,
        ),
        (
            "utxo_check_enabled".to_owned(),
            bool_field("utxo_check_enabled")?,
        ),
        (
            "utxo_check_degraded".to_owned(),
            bool_field("utxo_check_degraded")?,
        ),
        (
            "utxo_mass_spend_breaker_tripped".to_owned(),
            bool_field("utxo_mass_spend_breaker_tripped")?,
        ),
        (
            "utxo_breaker_observed_absent".to_owned(),
            u64_field("utxo_breaker_observed_absent")?,
        ),
        (
            "utxo_excluded_channels".to_owned(),
            u64_field("utxo_excluded_channels")?,
        ),
        (
            "utxo_absent_grace_channels".to_owned(),
            u64_field("utxo_absent_grace_channels")?,
        ),
        (
            "utxo_unchecked_channels".to_owned(),
            u64_field("utxo_unchecked_channels")?,
        ),
        (
            "utxo_needs_backfill_channels".to_owned(),
            u64_field("utxo_needs_backfill_channels")?,
        ),
        ("utxo_requests".to_owned(), u64_field("utxo_requests")?),
        (
            "utxo_backfill_blocks".to_owned(),
            u64_field("utxo_backfill_blocks")?,
        ),
        (
            "utxo_txid_refresh_blocks".to_owned(),
            u64_field("utxo_txid_refresh_blocks")?,
        ),
        (
            "utxo_check_duration_ms".to_owned(),
            u64_field("utxo_check_duration_ms")?,
        ),
        (
            "utxo_last_tip_height".to_owned(),
            opt_u64_field("utxo_last_tip_height")?,
        ),
    ]))
}

fn optional(text: Option<&String>) -> JsonValue {
    text.map_or(JsonValue::Null, string)
}

fn unit_fields(shown: &Shown) -> Vec<(&'static str, JsonValue)> {
    match shown {
        Err(e) => vec![("error", string(e.to_string()))],
        Ok(props) => [
            ("load_state", "LoadState"),
            ("active_state", "ActiveState"),
            ("sub_state", "SubState"),
            ("result", "Result"),
        ]
        .map(|(name, key)| (name, optional(props.get(key))))
        .into(),
    }
}

fn verdict_fields(reason: Option<Reason>) -> [(&'static str, JsonValue); 2] {
    [
        ("healthy", JsonValue::Bool(reason.is_none())),
        (
            "reason",
            reason.map_or(JsonValue::Null, |r| string(r.as_str())),
        ),
    ]
}

fn owned(members: Vec<(&'static str, JsonValue)>) -> JsonValue {
    JsonValue::Object(
        members
            .into_iter()
            .map(|(k, v)| (k.to_owned(), v))
            .collect(),
    )
}

pub fn report_value(report: &Report) -> JsonValue {
    let units = report.units.iter().map(|u| {
        let mut members = vec![("unit", string(&u.unit))];
        members.extend(verdict_fields(u.reason));
        members.extend(unit_fields(&u.shown));
        owned(members)
    });
    let checks = report.checks.iter().map(|c| {
        let mut members = vec![
            ("unit", string(&c.unit)),
            ("timer", string(&c.timer)),
            ("healthy", JsonValue::Bool(c.verdict.is_healthy())),
            ("state", string(c.verdict.state_str())),
            (
                "reason",
                c.verdict
                    .reason()
                    .map_or(JsonValue::Null, |r| string(r.as_str())),
            ),
        ];
        let trigger = c
            .last_trigger_monotonic
            .map_or(JsonValue::Null, |t| JsonValue::Int(t.into()));
        members.push(("last_trigger_monotonic", trigger));
        members.extend(unit_fields(&c.shown));
        owned(members)
    });
    let services = report.services.iter().map(|s| {
        let networks = s
            .networks
            .iter()
            .map(|(network, details)| (network.clone(), JsonValue::Object(details.clone())));
        (s.kind.clone(), JsonValue::Object(networks.collect()))
    });
    let readiness = report.readiness();
    let not_ready = readiness.issues.iter().map(ReadinessIssue::to_json);
    let mut members = vec![
        ("healthy", JsonValue::Bool(report.healthy())),
        ("ready", JsonValue::Bool(readiness.is_ready())),
        ("not_ready", JsonValue::Array(not_ready.collect())),
        ("units", JsonValue::Array(units.collect())),
        ("checks", JsonValue::Array(checks.collect())),
        ("services", JsonValue::Object(services.collect())),
    ];
    match &report.wireguard_routes {
        None => {}
        Some(Ok(overlaps)) => {
            members.push((
                "route_overlaps",
                JsonValue::Array(overlaps.iter().map(RouteOverlap::to_json).collect()),
            ));
        }
        Some(Err(err)) => {
            members.push(("route_overlaps", JsonValue::Null));
            members.push(("route_overlaps_error", string(err.to_string())));
        }
    }
    owned(members)
}

#[derive(Debug, Clone, Copy)]
enum Layout {
    /// One line, with a space after each `,` and `:`.
    Line,
    /// Two spaces per level, at this depth.
    Indented(usize),
}

impl Layout {
    fn deeper(self) -> Self {
        match self {
            Self::Line => Self::Line,
            Self::Indented(depth) => Self::Indented(depth + 1),
        }
    }

    fn before_item(self, out: &mut String, first: bool) {
        match self {
            Self::Line if !first => out.push_str(", "),
            Self::Line => {}
            Self::Indented(depth) => {
                if !first {
                    out.push(',');
                }
                out.push('\n');
                out.push_str(&"  ".repeat(depth + 1));
            }
        }
    }

    fn before_close(self, out: &mut String) {
        if let Self::Indented(depth) = self {
            out.push('\n');
            out.push_str(&"  ".repeat(depth));
        }
    }
}

fn write_value(out: &mut String, value: &JsonValue, layout: Layout) {
    let quoted = |text: &str| Json::String(text.to_owned()).to_string();
    match value {
        JsonValue::Null => out.push_str("null"),
        JsonValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        JsonValue::Int(n) => out.push_str(&n.to_string()),
        // The parser admits only finite floats, and Debug keeps a `.0` or an exponent.
        JsonValue::Float(x) => out.push_str(&format!("{x:?}")),
        JsonValue::Str(text) => out.push_str(&quoted(text)),
        JsonValue::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                layout.before_item(out, i == 0);
                write_value(out, item, layout.deeper());
            }
            if !items.is_empty() {
                layout.before_close(out);
            }
            out.push(']');
        }
        JsonValue::Object(members) => {
            out.push('{');
            for (i, (key, member)) in members.iter().enumerate() {
                layout.before_item(out, i == 0);
                out.push_str(&quoted(key));
                out.push_str(": ");
                write_value(out, member, layout.deeper());
            }
            if !members.is_empty() {
                layout.before_close(out);
            }
            out.push('}');
        }
    }
}

fn written(value: &JsonValue, layout: Layout) -> String {
    let mut out = String::new();
    write_value(&mut out, value, layout);
    out
}

pub(crate) fn format_json(value: &JsonValue) -> String {
    written(value, Layout::Indented(0))
}

/// The `--json` report, without a trailing newline.
pub fn render_json(report: &Report) -> String {
    format_json(&report_value(report))
}

/// The default report, without a trailing newline.
pub fn table(report: &Report) -> String {
    let units = report
        .units
        .iter()
        .map(|u| (&u.unit, &u.shown, u.reason.map_or("ok", Reason::as_str)));
    let checks = report
        .checks
        .iter()
        .map(|c| (&c.unit, &c.shown, c.verdict.health_label()));
    let mut rows = vec![("UNIT", "STATE", "HEALTH")];
    rows.extend(units.chain(checks).map(|(unit, shown, health)| {
        let state = shown
            .as_ref()
            .ok()
            .and_then(|props| prop(props, "ActiveState"))
            .filter(|state| !state.is_empty())
            .unwrap_or("unknown");
        (unit.as_str(), state, health)
    }));
    let unit_width = rows.iter().map(|r| r.0.chars().count()).max().unwrap_or(0);
    let state_width = rows.iter().map(|r| r.1.chars().count()).max().unwrap_or(0);
    let mut lines: Vec<String> = rows
        .iter()
        .map(|(unit, state, health)| {
            format!("{unit:<unit_width$}  {state:<state_width$}  {health}")
        })
        .collect();
    for service in &report.services {
        for (network, details) in &service.networks {
            if !details.is_empty() {
                let facts = written(&JsonValue::Object(details.clone()), Layout::Line);
                lines.push(format!("{} {network}: {facts}", service.kind));
                if service.kind == "rgs"
                    && let Some(utxo) = detail(details, "utxo_check_stats")
                {
                    let degraded =
                        utxo.get("utxo_check_degraded").and_then(JsonValue::as_bool) == Some(true);
                    let breaker = utxo
                        .get("utxo_mass_spend_breaker_tripped")
                        .and_then(JsonValue::as_bool)
                        == Some(true);
                    let absent = utxo
                        .get("utxo_breaker_observed_absent")
                        .and_then(JsonValue::as_u64)
                        .unwrap_or(0);
                    match (degraded, breaker) {
                        (true, true) => lines.push(format!(
                            "rgs {network} warning: UTXO spentness check degraded (mass-spend breaker tripped, observed_absent={absent}); inspect journalctl -u rgs-{network} and utxo_max_new_absent_pct"
                        )),
                        (true, false) => lines.push(format!(
                            "rgs {network} warning: UTXO spentness check degraded; see journalctl -u rgs-{network}"
                        )),
                        // RGS 9fbacc1 always sets degraded with breaker; keep (false, true) for future schemas.
                        (false, true) => lines.push(format!(
                            "rgs {network} warning: UTXO mass-spend breaker tripped (observed_absent={absent}); inspect journalctl -u rgs-{network} and utxo_max_new_absent_pct"
                        )),
                        (false, false) => {}
                    }
                }
            }
        }
    }
    match &report.wireguard_routes {
        None => {}
        Some(Ok(overlaps)) => {
            for overlap in overlaps {
                lines.push(overlap.warning_line());
            }
        }
        Some(Err(err)) => {
            lines.push(format!(
                "route warning: failed to check WireGuard route overlaps: {err}; run ip -4 route show to inspect routes manually."
            ));
        }
    }
    lines.join("\n")
}

/// The `--ready` table report, appending readiness status and any blocking reasons.
pub fn table_ready(report: &Report) -> String {
    let mut out = table(report);
    let readiness = report.readiness();
    if readiness.is_ready() {
        out.push_str("\nreadiness: ready");
    } else {
        out.push_str("\nreadiness: not ready");
        for issue in &readiness.issues {
            let _ = write!(out, "\n  - {}: {}", issue.subject(), issue.detail());
        }
        if readiness
            .issues
            .iter()
            .any(|i| matches!(i, ReadinessIssue::ProbeError { .. }))
        {
            out.push_str(
                "\nhint: if a probe failed on permissions, re-run as root (sudo tender-stack status --ready)",
            );
        }
    }
    out
}

#[cfg(test)]
mod tests;
