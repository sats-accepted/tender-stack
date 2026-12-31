//! Spec: specs/deployment-and-bootstrap.md: the pure core: what the host's answers mean and how the report is written.

use std::collections::BTreeMap;
use std::fmt::{self, Write as _};
use std::io;
use std::path::PathBuf;

use tender_stack_core::json::{Json, JsonValue, ParseError};
use tender_stack_core::keyword_enum;

use crate::manifest::Service;

/// Seconds a command or a request may take.
pub const TIMEOUT_SECS: u64 = 5;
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

fn prop<'a>(props: &'a Props, key: &str) -> Option<&'a str> {
    props.get(key).map(String::as_str)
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

/// A oneshot and its timer: `None` when healthy.
pub fn check_reason(
    timer: &Shown,
    trigger: &Result<u64, ProbeError>,
    service: &Shown,
) -> Option<Reason> {
    let (Ok(timer), Ok(service)) = (timer, service) else {
        return Some(Reason::SystemctlError);
    };
    if prop(timer, "LoadState") != Some("loaded") {
        return Some(Reason::TimerNotLoaded);
    }
    if prop(timer, "ActiveState") != Some("active") {
        return Some(Reason::TimerNotActive);
    }
    let Ok(trigger) = *trigger else {
        return Some(Reason::BusctlError);
    };
    if prop(service, "LoadState") != Some("loaded") {
        return Some(Reason::NotLoaded);
    }
    let active = prop(service, "ActiveState");
    if active == Some("failed") {
        return Some(Reason::Failed);
    }
    if !matches!(prop(service, "Result"), Some("success" | "")) {
        return Some(Reason::BadResult);
    }
    if active == Some("inactive") && matches!(prop(service, "Job"), None | Some("" | "0")) {
        let entered = prop(service, "InactiveEnterTimestampMonotonic")
            .filter(|text| text.bytes().all(|b| b.is_ascii_digit()))
            .and_then(|text| text.parse::<u64>().ok());
        let Some(entered) = entered else {
            return Some(Reason::SystemctlError);
        };
        // A trigger whose job failed on a dependency leaves the service as it was.
        if trigger > 0 && trigger > entered {
            return Some(Reason::DependencyFailedTrigger);
        }
    }
    None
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
    pub reason: Option<Reason>,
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
}

impl Report {
    pub fn healthy(&self) -> bool {
        self.units.iter().all(|u| u.reason.is_none())
            && self.checks.iter().all(|c| c.reason.is_none())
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
        let mut members = vec![("unit", string(&c.unit)), ("timer", string(&c.timer))];
        members.extend(verdict_fields(c.reason));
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
    object([
        ("healthy", JsonValue::Bool(report.healthy())),
        ("units", JsonValue::Array(units.collect())),
        ("checks", JsonValue::Array(checks.collect())),
        ("services", JsonValue::Object(services.collect())),
    ])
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
    let units = report.units.iter().map(|u| (&u.unit, &u.shown, u.reason));
    let checks = report.checks.iter().map(|c| (&c.unit, &c.shown, c.reason));
    let mut rows = vec![("UNIT", "STATE", "HEALTH")];
    rows.extend(units.chain(checks).map(|(unit, shown, reason)| {
        let state = shown
            .as_ref()
            .ok()
            .and_then(|props| prop(props, "ActiveState"))
            .filter(|state| !state.is_empty())
            .unwrap_or("unknown");
        (unit.as_str(), state, reason.map_or("ok", Reason::as_str))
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
            }
        }
    }
    lines.join("\n")
}

#[cfg(test)]
mod tests;
