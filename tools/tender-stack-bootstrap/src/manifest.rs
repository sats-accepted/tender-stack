//! Spec: specs/deployment-and-bootstrap.md: the host's manifest, which `nixosModules.deployment` writes.

use std::collections::BTreeSet;
use std::path::PathBuf;

use tender_stack_core::json::JsonValue;
use tender_stack_core::types::{Network, ProfileKind};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Manifest {
    pub anchor_reserve_per_channel_sats: u64,
    pub profile: ProfileKind,
    pub network: Network,
    pub state_dir: PathBuf,
    pub tender_stack: PathBuf,
    pub bitcoin_cli: PathBuf,
    /// `None` exactly on `wallet-backend`.
    pub node: Option<Node>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    pub cli: PathBuf,
    pub export_seed: PathBuf,
    pub lsps2: Option<Lsps2>,
    pub peers: Vec<Peer>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Lsps2 {
    pub advertise_service: bool,
    pub opening_fee_ppm: u64,
    pub min_opening_fee_msat: u64,
    pub min_payment_size_msat: u64,
    pub max_payment_size_msat: u64,
    pub over_provisioning_ppm: u64,
}

impl Lsps2 {
    /// The largest channel one JIT open takes from the wallet: the largest payment, before the
    /// opening fee is taken off it, plus the over-provisioning.
    pub fn ceiling_sats(&self) -> u64 {
        let amount = u128::from(self.max_payment_size_msat);
        let over = amount * u128::from(self.over_provisioning_ppm) / 1_000_000;
        u64::try_from((amount + over) / 1000).unwrap_or(u64::MAX)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Peer {
    pub pubkey: String,
    pub address: String,
    pub capacity_sats: u64,
    pub announce: bool,
}

fn field<'a>(value: &'a JsonValue, key: &str) -> Result<&'a JsonValue, String> {
    value.get(key).ok_or_else(|| format!("{key} is missing"))
}

fn string<'a>(value: &'a JsonValue, key: &str) -> Result<&'a str, String> {
    field(value, key)?
        .as_str()
        .ok_or_else(|| format!("{key} is not a string"))
}

fn number(value: &JsonValue, key: &str) -> Result<u64, String> {
    field(value, key)?
        .as_u64()
        .ok_or_else(|| format!("{key} is not an unsigned integer"))
}

fn boolean(value: &JsonValue, key: &str) -> Result<bool, String> {
    field(value, key)?
        .as_bool()
        .ok_or_else(|| format!("{key} is not a boolean"))
}

fn lsps2(value: &JsonValue) -> Result<Option<Lsps2>, String> {
    if *value == JsonValue::Null {
        return Ok(None);
    }
    Ok(Some(Lsps2 {
        advertise_service: boolean(value, "advertise_service")?,
        opening_fee_ppm: number(value, "opening_fee_ppm")?,
        min_opening_fee_msat: number(value, "min_opening_fee_msat")?,
        min_payment_size_msat: number(value, "min_payment_size_msat")?,
        max_payment_size_msat: number(value, "max_payment_size_msat")?,
        over_provisioning_ppm: number(value, "over_provisioning_ppm")?,
    }))
}

fn peer(value: &JsonValue, has_alias: bool) -> Result<Peer, String> {
    let uri = string(value, "uri")?;
    let (pubkey, address) = uri
        .split_once('@')
        .ok_or_else(|| format!("peer uri {uri} has no @"))?;
    let announce = boolean(value, "announce")?;
    if announce && !has_alias {
        return Err(format!(
            "peer {pubkey} is announced and the node has no alias"
        ));
    }
    Ok(Peer {
        pubkey: pubkey.into(),
        address: address.into(),
        capacity_sats: number(value, "capacity_sats")?,
        announce,
    })
}

impl Manifest {
    pub fn parse(text: &str) -> Result<Self, String> {
        let root = JsonValue::parse(text).map_err(|e| e.to_string())?;
        let profile = string(&root, "profile")?;
        let profile = ProfileKind::parse(profile).ok_or_else(|| format!("profile {profile}?"))?;
        let network = string(&root, "network")?;
        let network = Network::parse(network).ok_or_else(|| format!("network {network}?"))?;
        let tools = field(&root, "tools")?;
        let has_alias = match field(&root, "alias")? {
            JsonValue::Null => false,
            JsonValue::Str(_) => true,
            _ => return Err("alias is neither null nor a string".into()),
        };
        let peers = field(&root, "peers")?
            .as_array()
            .ok_or("peers is not an array")?
            .iter()
            .map(|p| peer(p, has_alias))
            .collect::<Result<Vec<_>, _>>()?;
        let mut seen = BTreeSet::new();
        if let Some(twice) = peers.iter().find(|p| !seen.insert(&p.pubkey)) {
            return Err(format!("peer {} is listed twice", twice.pubkey));
        }
        let node = if profile == ProfileKind::WalletBackend {
            if !peers.is_empty() {
                return Err("wallet-backend has peers".into());
            }
            None
        } else {
            Some(Node {
                cli: string(tools, "ldk_server_cli")?.into(),
                export_seed: string(tools, "ldk_server_export_seed")?.into(),
                lsps2: lsps2(field(&root, "lsps2")?)?,
                peers,
            })
        };
        Ok(Self {
            anchor_reserve_per_channel_sats: number(&root, "anchor_reserve_per_channel_sats")?,
            profile,
            network,
            state_dir: string(&root, "state_dir")?.into(),
            tender_stack: string(tools, "tender_stack")?.into(),
            bitcoin_cli: string(tools, "bitcoin_cli")?.into(),
            node,
        })
    }

    pub fn peers(&self) -> &[Peer] {
        self.node.as_ref().map_or(&[], |n| &n.peers)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn manifest(alias: &str, peers: &[&str]) -> Result<Manifest, String> {
        let peers: Vec<_> = peers
            .iter()
            .map(|pubkey| {
                format!(
                    r#"{{"uri": "{pubkey}@127.0.0.1:9735", "capacity_sats": 1000,
                        "announce": false}}"#
                )
            })
            .collect();
        Manifest::parse(&format!(
            r#"{{"anchor_reserve_per_channel_sats": 25000, "profile": "routing-node",
                "network": "regtest", "alias": {alias}, "lsps2": null, "state_dir": "s",
                "peers": [{}], "tools": {{"tender_stack": "a", "bitcoin_cli": "b",
                "ldk_server_cli": "c", "ldk_server_export_seed": "d"}}}}"#,
            peers.join(",")
        ))
    }

    #[test]
    fn refuses_a_repeated_peer_and_an_alias_of_another_type() {
        assert_eq!(
            manifest("null", &["02aa", "02bb"]).map(|m| m.peers().len()),
            Ok(2)
        );
        assert_eq!(
            manifest("\"node\"", &["02aa", "02aa"]),
            Err("peer 02aa is listed twice".into())
        );
        for alias in ["true", "7", "{}"] {
            assert_eq!(
                manifest(alias, &[]),
                Err("alias is neither null nor a string".into())
            );
        }
    }

    #[test]
    fn the_ceiling_does_not_saturate_before_dividing() {
        let lsps2 = |max_payment_size_msat, over_provisioning_ppm| Lsps2 {
            advertise_service: false,
            opening_fee_ppm: 0,
            min_opening_fee_msat: 0,
            min_payment_size_msat: 0,
            max_payment_size_msat,
            over_provisioning_ppm,
        };
        assert_eq!(lsps2(250_000_000, 1_000_000).ceiling_sats(), 500_000);
        assert_eq!(lsps2(u64::MAX, 1_000_000).ceiling_sats(), u64::MAX / 500);
    }
}
