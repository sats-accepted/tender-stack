//! Spec: specs/deployment-and-bootstrap.md: pure classifier for WireGuard tunnel IPv4 overlaps in `ip -4 -j route show` output.

use std::fmt;
use std::net::Ipv4Addr;

use tender_stack_core::json::JsonValue;

use crate::manifest::WireguardTunnel;
use crate::verdict::{object, string};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RouteParseError {
    NotAnArray { table: &'static str },
    InvalidEntry { table: &'static str, index: usize },
}

impl fmt::Display for RouteParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotAnArray { table } => {
                write!(f, "ip route show table {table}: expected a JSON array")
            }
            Self::InvalidEntry { table, index } => {
                write!(
                    f,
                    "ip route show table {table}: entry {index} is not a JSON object"
                )
            }
        }
    }
}

impl std::error::Error for RouteParseError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OverlapKind {
    OnLinkSubnet { prefix: String },
    LocalAddress,
    MatchesGateway { dst: String },
    NonUnicast { route_type: String, dst: String },
}

impl OverlapKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::OnLinkSubnet { .. } => "on_link_subnet",
            Self::LocalAddress => "local_address",
            Self::MatchesGateway { .. } => "matches_gateway",
            Self::NonUnicast { .. } => "non_unicast",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RouteOverlap {
    pub unit: String,
    pub interface: String,
    pub label: String,
    pub address: Ipv4Addr,
    pub route_dev: Option<String>,
    pub kind: OverlapKind,
    pub options: String,
}

impl RouteOverlap {
    pub fn warning_line(&self) -> String {
        let unit = &self.unit;
        let iface = &self.interface;
        let label = &self.label;
        let addr = self.address;
        let options = &self.options;
        match &self.kind {
            OverlapKind::OnLinkSubnet { prefix } => {
                let dev = self.route_dev.as_deref().unwrap_or("another interface");
                format!(
                    "route warning: {unit} ({iface}): {label} {addr} overlaps existing on-link route {prefix} on {dev}; change {options} and rebuild."
                )
            }
            OverlapKind::LocalAddress => {
                let dev = self.route_dev.as_deref().unwrap_or("this host");
                format!(
                    "route warning: {unit} ({iface}): {label} {addr} is already assigned locally on {dev}; inspect ip -4 addr show to {addr}, or change {options} and rebuild."
                )
            }
            OverlapKind::MatchesGateway { dst } => {
                let dev = self.route_dev.as_deref().unwrap_or("another interface");
                format!(
                    "route warning: {unit} ({iface}): {label} {addr} matches gateway {addr} for route {dst} on {dev}; change {options} and rebuild."
                )
            }
            OverlapKind::NonUnicast { route_type, dst } => {
                let dev = self.route_dev.as_deref().unwrap_or("this host");
                format!(
                    "route warning: {unit} ({iface}): {label} {addr} collides with {route_type} route {dst} on {dev}; change {options} and rebuild."
                )
            }
        }
    }

    pub fn to_json(&self) -> JsonValue {
        let (route_dst, route_type) = match &self.kind {
            OverlapKind::OnLinkSubnet { prefix } => (string(prefix), JsonValue::Null),
            OverlapKind::LocalAddress => (string(self.address.to_string()), string("local")),
            OverlapKind::MatchesGateway { dst } => (string(dst), JsonValue::Null),
            OverlapKind::NonUnicast { route_type, dst } => (string(dst), string(route_type)),
        };
        let route_dev = self.route_dev.as_deref().map_or(JsonValue::Null, string);
        object([
            ("unit", string(&self.unit)),
            ("interface", string(&self.interface)),
            ("label", string(&self.label)),
            ("address", string(self.address.to_string())),
            ("kind", string(self.kind.as_str())),
            ("route_dst", route_dst),
            ("route_type", route_type),
            ("route_dev", route_dev),
            ("options", string(&self.options)),
        ])
    }
}

fn is_default_dst(dst: &str) -> bool {
    matches!(dst, "default" | "0.0.0.0/1" | "128.0.0.0/1")
}

fn parse_ipv4_prefix(dst: &str) -> Option<(u32, u8)> {
    let (addr_str, len) = match dst.split_once('/') {
        Some((addr, len)) => {
            let len: u8 = len.parse().ok()?;
            if len > 32 {
                return None;
            }
            (addr, len)
        }
        None => (dst, 32),
    };
    let addr: Ipv4Addr = addr_str.parse().ok()?;
    Some((u32::from(addr), len))
}

fn prefix_contains(net: u32, len: u8, target: Ipv4Addr) -> bool {
    if len == 0 {
        return true;
    }
    let mask = u32::MAX << (32 - u32::from(len));
    (net & mask) == (u32::from(target) & mask)
}

fn route_gateway(entry: &JsonValue) -> Option<&str> {
    entry
        .get("gateway")
        .and_then(JsonValue::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            entry
                .get("via")
                .and_then(|via| via.get("host"))
                .and_then(JsonValue::as_str)
                .filter(|s| !s.is_empty())
        })
}

fn validate_entries<'a>(
    value: &'a JsonValue,
    table: &'static str,
) -> Result<&'a [JsonValue], RouteParseError> {
    let items = value
        .as_array()
        .ok_or(RouteParseError::NotAnArray { table })?;
    for (index, item) in items.iter().enumerate() {
        if !matches!(item, JsonValue::Object(_)) {
            return Err(RouteParseError::InvalidEntry { table, index });
        }
    }
    Ok(items)
}

fn push_unique(overlaps: &mut Vec<RouteOverlap>, item: RouteOverlap) {
    if !overlaps.contains(&item) {
        overlaps.push(item);
    }
}

fn classify_main_entry(
    tunnel: &WireguardTunnel,
    entry: &JsonValue,
    overlaps: &mut Vec<RouteOverlap>,
) {
    let dst = entry.get("dst").and_then(JsonValue::as_str);
    let route_type = entry
        .get("type")
        .and_then(JsonValue::as_str)
        .unwrap_or("unicast");
    let hops: &[JsonValue] = entry
        .get("nexthops")
        .and_then(JsonValue::as_array)
        .unwrap_or(std::slice::from_ref(entry));

    for hop in hops {
        let dev = hop.get("dev").and_then(JsonValue::as_str);
        if dev == Some(tunnel.interface.as_str()) {
            continue;
        }
        let gateway = route_gateway(hop);
        for target in &tunnel.addresses {
            let target_str = target.address.to_string();
            let make = |kind| RouteOverlap {
                unit: tunnel.unit.clone(),
                interface: tunnel.interface.clone(),
                label: target.label.clone(),
                address: target.address,
                route_dev: dev.map(str::to_owned),
                kind,
                options: target.options.clone(),
            };

            if gateway == Some(target_str.as_str()) {
                push_unique(
                    overlaps,
                    make(OverlapKind::MatchesGateway {
                        dst: dst.unwrap_or("default").to_owned(),
                    }),
                );
                continue;
            }
            if gateway.is_some() {
                continue;
            }
            let Some(dst) = dst.filter(|s| !s.is_empty()) else {
                continue;
            };
            if is_default_dst(dst) {
                continue;
            }
            let Some((net, len)) = parse_ipv4_prefix(dst) else {
                continue;
            };
            if !prefix_contains(net, len, target.address) {
                continue;
            }
            let kind = if route_type == "unicast" {
                OverlapKind::OnLinkSubnet {
                    prefix: dst.to_owned(),
                }
            } else if len == 32 {
                OverlapKind::NonUnicast {
                    route_type: route_type.to_owned(),
                    dst: dst.to_owned(),
                }
            } else {
                continue;
            };
            push_unique(overlaps, make(kind));
        }
    }
}

fn classify_local_entry(
    tunnel: &WireguardTunnel,
    entry: &JsonValue,
    overlaps: &mut Vec<RouteOverlap>,
) {
    let dev = entry.get("dev").and_then(JsonValue::as_str);
    if dev == Some(tunnel.interface.as_str()) {
        return;
    }
    let Some(dst) = entry.get("dst").and_then(JsonValue::as_str) else {
        return;
    };
    let Some((net, len)) = parse_ipv4_prefix(dst) else {
        return;
    };
    let route_type = entry
        .get("type")
        .and_then(JsonValue::as_str)
        .unwrap_or("unicast");

    for target in &tunnel.addresses {
        if !prefix_contains(net, len, target.address) {
            continue;
        }
        let kind = if route_type == "local" {
            OverlapKind::LocalAddress
        } else {
            OverlapKind::NonUnicast {
                route_type: route_type.to_owned(),
                dst: dst.to_owned(),
            }
        };
        push_unique(
            overlaps,
            RouteOverlap {
                unit: tunnel.unit.clone(),
                interface: tunnel.interface.clone(),
                label: target.label.clone(),
                address: target.address,
                route_dev: dev.map(str::to_owned),
                kind,
                options: target.options.clone(),
            },
        );
    }
}

pub fn classify_overlaps(
    tunnels: &[WireguardTunnel],
    main_routes: &JsonValue,
    local_routes: &JsonValue,
) -> Result<Vec<RouteOverlap>, RouteParseError> {
    let main_entries = validate_entries(main_routes, "main")?;
    let local_entries = validate_entries(local_routes, "local")?;
    let mut overlaps = Vec::new();
    for tunnel in tunnels {
        for entry in main_entries {
            classify_main_entry(tunnel, entry, &mut overlaps);
        }
        for entry in local_entries {
            classify_local_entry(tunnel, entry, &mut overlaps);
        }
    }
    Ok(overlaps)
}

#[cfg(test)]
mod tests;
