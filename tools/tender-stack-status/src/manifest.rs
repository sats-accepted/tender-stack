//! Spec: specs/deployment-and-bootstrap.md: what the configuration enables, as written at build time.

use std::fmt;
use std::io;
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};

use tender_stack_core::json::{JsonValue, ParseError};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Manifest {
    pub tools: Tools,
    pub daemons: Vec<Daemon>,
    pub checks: Vec<Check>,
    pub pairing: Vec<PairingEntry>,
    pub wireguard: Option<WireguardCheck>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WireguardCheck {
    pub ip: PathBuf,
    pub tunnels: Vec<WireguardTunnel>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WireguardTunnel {
    pub unit: String,
    pub interface: String,
    pub addresses: Vec<TunnelAddress>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TunnelAddress {
    pub label: String,
    pub address: Ipv4Addr,
    pub options: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingEntry {
    pub network: String,
    pub esplora: Option<String>,
    pub vss: Option<String>,
    pub rgs: Option<String>,
    pub rgs_pruned: Option<String>,
    pub lsp_address: Option<String>,
    pub lsps2_token_required: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tools {
    pub systemctl: PathBuf,
    pub busctl: PathBuf,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Daemon {
    pub unit: String,
    /// `None` for a helper unit, whose state is all there is to report.
    pub service: Option<Service>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Service {
    pub network: String,
    pub kind: Kind,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    Bitcoind {
        cli: PathBuf,
    },
    Esplora {
        url: String,
    },
    Rgs {
        update_time: PathBuf,
        max_age_secs: Option<u64>,
        snapshot_stats: Option<PathBuf>,
        utxo_check_stats: Option<PathBuf>,
    },
    VssServer {
        pgbackrest: Option<PathBuf>,
    },
    LdkServer {
        cli: PathBuf,
        funding_coins: bool,
        utxo_pool_status_file: Option<PathBuf>,
        utxo_pool_interval_secs: Option<u64>,
    },
    /// A service with no facts beyond its unit's state.
    Other(String),
}

impl Kind {
    pub fn name(&self) -> &str {
        match self {
            Self::Bitcoind { .. } => "bitcoind",
            Self::Esplora { .. } => "esplora",
            Self::Rgs { .. } => "rgs",
            Self::VssServer { .. } => "vss-server",
            Self::LdkServer { .. } => "ldk-server",
            Self::Other(name) => name,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Check {
    pub service: String,
    pub timer: String,
}

/// A member that is absent or of another type, by its path in the manifest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FieldError {
    pub field: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ManifestErrorKind {
    Read { kind: io::ErrorKind, cause: String },
    Json(ParseError),
    Field(FieldError),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ManifestError {
    pub path: PathBuf,
    pub kind: ManifestErrorKind,
}

impl fmt::Display for ManifestError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let path = self.path.display();
        match &self.kind {
            ManifestErrorKind::Read { cause, .. } => {
                write!(f, "cannot read the manifest {path}: {cause}")
            }
            ManifestErrorKind::Json(e) => write!(f, "cannot parse the manifest {path}: {e}"),
            ManifestErrorKind::Field(FieldError { field }) => write!(
                f,
                "cannot use the manifest {path}: {field} is missing or of another type"
            ),
        }
    }
}

impl std::error::Error for ManifestError {}

fn member<'a, T>(
    value: &'a JsonValue,
    at: &str,
    key: &str,
    read: fn(&'a JsonValue) -> Option<T>,
) -> Result<T, FieldError> {
    value.get(key).and_then(read).ok_or_else(|| FieldError {
        field: format!("{at}{key}"),
    })
}

fn text(value: &JsonValue, at: &str, key: &str) -> Result<String, FieldError> {
    member(value, at, key, JsonValue::as_str).map(str::to_owned)
}

fn path(value: &JsonValue, at: &str, key: &str) -> Result<PathBuf, FieldError> {
    text(value, at, key).map(PathBuf::from)
}

fn list<T>(
    root: &JsonValue,
    key: &str,
    read: fn(&JsonValue, &str) -> Result<T, FieldError>,
) -> Result<Vec<T>, FieldError> {
    member(root, "", key, JsonValue::as_array)?
        .iter()
        .enumerate()
        .map(|(i, entry)| read(entry, &format!("{key}[{i}].")))
        .collect()
}

fn daemon(entry: &JsonValue, at: &str) -> Result<Daemon, FieldError> {
    let unit = text(entry, at, "unit")?;
    if entry.get("kind").is_none() {
        return Ok(Daemon {
            unit,
            service: None,
        });
    }
    let kind = match member(entry, at, "kind", JsonValue::as_str)? {
        "bitcoind" => Kind::Bitcoind {
            cli: path(entry, at, "cli")?,
        },
        "esplora" => Kind::Esplora {
            url: text(entry, at, "url")?,
        },
        "rgs" => Kind::Rgs {
            update_time: path(entry, at, "update_time")?,
            max_age_secs: optional_u64(entry, at, "max_age_secs")?,
            snapshot_stats: optional_text(entry, at, "snapshot_stats")?.map(PathBuf::from),
            utxo_check_stats: optional_text(entry, at, "utxo_check_stats")?.map(PathBuf::from),
        },
        "vss-server" => Kind::VssServer {
            pgbackrest: match entry.get("pgbackrest") {
                Some(JsonValue::Null) => None,
                _ => Some(path(entry, at, "pgbackrest")?),
            },
        },
        "ldk-server" => Kind::LdkServer {
            cli: path(entry, at, "cli")?,
            funding_coins: optional_bool(entry, at, "funding_coins")?,
            utxo_pool_status_file: optional_text(entry, at, "utxo_pool_status_file")?
                .map(PathBuf::from),
            utxo_pool_interval_secs: optional_u64(entry, at, "utxo_pool_interval_secs")?,
        },
        other => Kind::Other(other.to_owned()),
    };
    Ok(Daemon {
        unit,
        service: Some(Service {
            network: text(entry, at, "network")?,
            kind,
        }),
    })
}

fn optional_bool(value: &JsonValue, at: &str, key: &str) -> Result<bool, FieldError> {
    match value.get(key) {
        None | Some(JsonValue::Null) => Ok(false),
        Some(JsonValue::Bool(b)) => Ok(*b),
        Some(_) => Err(FieldError {
            field: format!("{at}{key}"),
        }),
    }
}

fn optional_u64(value: &JsonValue, at: &str, key: &str) -> Result<Option<u64>, FieldError> {
    match value.get(key) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(v) => v.as_u64().map(Some).ok_or_else(|| FieldError {
            field: format!("{at}{key}"),
        }),
    }
}

fn optional_text(value: &JsonValue, at: &str, key: &str) -> Result<Option<String>, FieldError> {
    match value.get(key) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(JsonValue::Str(s)) => Ok(Some(s.clone())),
        Some(_) => Err(FieldError {
            field: format!("{at}{key}"),
        }),
    }
}

fn pairing(entry: &JsonValue, at: &str) -> Result<PairingEntry, FieldError> {
    Ok(PairingEntry {
        network: text(entry, at, "network")?,
        esplora: optional_text(entry, at, "esplora")?,
        vss: optional_text(entry, at, "vss")?,
        rgs: optional_text(entry, at, "rgs")?,
        rgs_pruned: optional_text(entry, at, "rgs_pruned")?,
        lsp_address: optional_text(entry, at, "lsp_address")?,
        lsps2_token_required: optional_bool(entry, at, "lsps2_token_required")?,
    })
}

fn check(entry: &JsonValue, at: &str) -> Result<Check, FieldError> {
    Ok(Check {
        service: text(entry, at, "service")?,
        timer: text(entry, at, "timer")?,
    })
}

fn tunnel_address(entry: &JsonValue, at: &str) -> Result<TunnelAddress, FieldError> {
    let raw = text(entry, at, "address")?;
    let address = raw.parse::<Ipv4Addr>().map_err(|_| FieldError {
        field: format!("{at}address"),
    })?;
    Ok(TunnelAddress {
        label: text(entry, at, "label")?,
        address,
        options: text(entry, at, "options")?,
    })
}

fn wireguard_tunnel(entry: &JsonValue, at: &str) -> Result<WireguardTunnel, FieldError> {
    Ok(WireguardTunnel {
        unit: text(entry, at, "unit")?,
        interface: text(entry, at, "interface")?,
        addresses: member(entry, at, "addresses", JsonValue::as_array)?
            .iter()
            .enumerate()
            .map(|(i, item)| tunnel_address(item, &format!("{at}addresses[{i}].")))
            .collect::<Result<_, _>>()?,
    })
}

fn wireguard_tunnels(root: &JsonValue) -> Result<Vec<WireguardTunnel>, FieldError> {
    match root.get("wireguard_tunnels") {
        None | Some(JsonValue::Null) => Ok(Vec::new()),
        Some(value) => value
            .as_array()
            .ok_or_else(|| FieldError {
                field: "wireguard_tunnels".to_owned(),
            })?
            .iter()
            .enumerate()
            .map(|(i, entry)| wireguard_tunnel(entry, &format!("wireguard_tunnels[{i}].")))
            .collect(),
    }
}

fn from_value(root: &JsonValue) -> Result<Manifest, FieldError> {
    let tools = member(root, "", "tools", Some)?;
    let ip = optional_text(tools, "tools.", "ip")?.map(PathBuf::from);
    let tunnels = wireguard_tunnels(root)?;
    let wireguard = if tunnels.is_empty() {
        None
    } else {
        let ip = ip.ok_or_else(|| FieldError {
            field: "tools.ip".to_owned(),
        })?;
        Some(WireguardCheck { ip, tunnels })
    };
    Ok(Manifest {
        tools: Tools {
            systemctl: path(tools, "tools.", "systemctl")?,
            busctl: path(tools, "tools.", "busctl")?,
        },
        daemons: list(root, "daemons", daemon)?,
        checks: list(root, "checks", check)?,
        pairing: list(root, "pairing", pairing)?,
        wireguard,
    })
}

impl Manifest {
    pub fn parse(text: &str) -> Result<Self, ManifestErrorKind> {
        let root = JsonValue::parse(text).map_err(ManifestErrorKind::Json)?;
        from_value(&root).map_err(ManifestErrorKind::Field)
    }

    pub fn load(path: &Path) -> Result<Self, ManifestError> {
        std::fs::read_to_string(path)
            .map_err(|e| ManifestErrorKind::Read {
                kind: e.kind(),
                cause: e.to_string(),
            })
            .and_then(|text| Self::parse(&text))
            .map_err(|kind| ManifestError {
                path: path.to_owned(),
                kind,
            })
    }
}

#[cfg(test)]
mod tests;
