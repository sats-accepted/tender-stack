//! Spec: specs/deployment-and-bootstrap.md: what the host's commands print, read into the engine's types.

use tender_stack_core::json::JsonValue;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceStatus {
    pub healthy: bool,
    /// Each unit `tender-stack status` reports, with its health.
    pub units: Vec<(String, bool)>,
}

impl ServiceStatus {
    pub fn unhealthy(&self) -> Vec<String> {
        self.units
            .iter()
            .filter(|(_, healthy)| !healthy)
            .map(|(unit, _)| unit.clone())
            .collect()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ChainInfo {
    pub blocks: u64,
    pub headers: u64,
    pub initial_block_download: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NodeInfo {
    pub node_id: String,
    pub best_block_height: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Balances {
    pub total_onchain_balance_sats: u64,
    pub spendable_onchain_balance_sats: u64,
    pub total_anchor_channels_reserve_sats: u64,
    pub total_lightning_balance_sats: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Channel {
    pub counterparty: String,
    pub user_channel_id: String,
    /// `txid:vout`, once the funding transaction is negotiated.
    pub funding_txo: Option<String>,
    pub confirmations: u64,
    pub is_outbound: bool,
    pub is_channel_ready: bool,
    pub is_usable: bool,
    pub is_announced: bool,
    pub closing: bool,
}

fn parse(text: &str) -> Result<JsonValue, String> {
    JsonValue::parse(text).map_err(|e| e.to_string())
}

fn required<'a, T>(
    value: &'a JsonValue,
    key: &str,
    read: fn(&'a JsonValue) -> Option<T>,
) -> Result<T, String> {
    value
        .get(key)
        .and_then(read)
        .ok_or_else(|| format!("{key} is missing or of another type"))
}

/// A field the server leaves `null` until it has a value.
fn optional<'a, T>(
    value: &'a JsonValue,
    key: &str,
    read: fn(&'a JsonValue) -> Option<T>,
) -> Result<Option<T>, String> {
    match value.get(key) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(present) => read(present)
            .map(Some)
            .ok_or_else(|| format!("{key} is of another type")),
    }
}

pub fn service_status(text: &str) -> Result<ServiceStatus, String> {
    let root = parse(text)?;
    let mut units = Vec::new();
    for list in ["units", "checks"] {
        for entry in required(&root, list, JsonValue::as_array)? {
            units.push((
                required(entry, "unit", JsonValue::as_str)?.to_owned(),
                required(entry, "healthy", JsonValue::as_bool)?,
            ));
        }
    }
    Ok(ServiceStatus {
        healthy: required(&root, "healthy", JsonValue::as_bool)?,
        units,
    })
}

pub fn chain_info(text: &str) -> Result<ChainInfo, String> {
    let root = parse(text)?;
    Ok(ChainInfo {
        blocks: required(&root, "blocks", JsonValue::as_u64)?,
        headers: required(&root, "headers", JsonValue::as_u64)?,
        initial_block_download: required(&root, "initialblockdownload", JsonValue::as_bool)?,
    })
}

pub fn node_info(text: &str) -> Result<NodeInfo, String> {
    let root = parse(text)?;
    let block = root
        .get("current_best_block")
        .ok_or("current_best_block is missing")?;
    Ok(NodeInfo {
        node_id: required(&root, "node_id", JsonValue::as_str)?.to_owned(),
        best_block_height: required(block, "height", JsonValue::as_u64)?,
    })
}

pub fn balances(text: &str) -> Result<Balances, String> {
    let root = parse(text)?;
    let sats = |key| required(&root, key, JsonValue::as_u64);
    Ok(Balances {
        total_onchain_balance_sats: sats("total_onchain_balance_sats")?,
        spendable_onchain_balance_sats: sats("spendable_onchain_balance_sats")?,
        total_anchor_channels_reserve_sats: sats("total_anchor_channels_reserve_sats")?,
        total_lightning_balance_sats: sats("total_lightning_balance_sats")?,
    })
}

fn channel(value: &JsonValue) -> Result<Channel, String> {
    let flag = |key| required(value, key, JsonValue::as_bool);
    let text = |key| required(value, key, JsonValue::as_str).map(str::to_owned);
    let funding_txo = match value.get("funding_txo") {
        None | Some(JsonValue::Null) => None,
        Some(outpoint) => {
            let txid = required(outpoint, "txid", JsonValue::as_str)?;
            let vout = required(outpoint, "vout", JsonValue::as_u64)?;
            (!txid.is_empty()).then(|| format!("{txid}:{vout}"))
        }
    };
    // ChannelShutdownState: 0 unspecified, 1 not shutting down, anything above is closing.
    let shutdown = optional(value, "channel_shutdown_state", JsonValue::as_u64)?;
    Ok(Channel {
        counterparty: text("counterparty_node_id")?,
        user_channel_id: text("user_channel_id")?,
        funding_txo,
        confirmations: optional(value, "confirmations", JsonValue::as_u64)?.unwrap_or(0),
        is_outbound: flag("is_outbound")?,
        is_channel_ready: flag("is_channel_ready")?,
        is_usable: flag("is_usable")?,
        is_announced: flag("is_announced")?,
        closing: shutdown.is_some_and(|state| state > 1),
    })
}

pub fn channels(text: &str) -> Result<Vec<Channel>, String> {
    let root = parse(text)?;
    required(&root, "channels", JsonValue::as_array)?
        .iter()
        .map(channel)
        .collect()
}

pub fn address(text: &str) -> Result<String, String> {
    let root = parse(text)?;
    let address = required(&root, "address", JsonValue::as_str)?;
    if address.is_empty() || !address.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return Err("address is not an on-chain address".into());
    }
    Ok(address.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_a_channel() {
        let text = r#"{"channels": [{
            "counterparty_node_id": "02aa", "user_channel_id": "7",
            "funding_txo": {"txid": "ab", "vout": 1}, "confirmations": 3,
            "is_outbound": true, "is_channel_ready": true, "is_usable": false,
            "is_announced": true, "channel_shutdown_state": 2,
            "short_channel_id": 17592186044416000000
        }, {
            "counterparty_node_id": "02bb", "user_channel_id": "8",
            "funding_txo": null, "confirmations": null,
            "is_outbound": false, "is_channel_ready": false, "is_usable": false,
            "is_announced": false, "channel_shutdown_state": 1
        }]}"#;
        let read = channels(text).expect("two channels");
        assert_eq!(read[0].funding_txo.as_deref(), Some("ab:1"));
        assert_eq!((read[0].confirmations, read[0].closing), (3, true));
        assert_eq!(read[1].funding_txo, None);
        assert_eq!((read[1].confirmations, read[1].closing), (0, false));
    }

    #[test]
    fn names_the_field_it_cannot_read() {
        assert_eq!(
            chain_info(r#"{"blocks": 1, "headers": "1"}"#),
            Err("headers is missing or of another type".into())
        );
        assert_eq!(
            address(r#"{"address": "bc1q x"}"#),
            Err("address is not an on-chain address".into())
        );
    }
}
