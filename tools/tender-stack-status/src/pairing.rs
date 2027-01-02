//! Spec: specs/deployment-and-bootstrap.md: pure client pairing resolution and formatting.

use tender_stack_core::json::JsonValue;

use crate::manifest::PairingEntry;
use crate::verdict::{Report, format_json, object, string};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedPairing {
    pub network: String,
    pub esplora: Option<String>,
    pub vss: Option<String>,
    pub rgs: Option<String>,
    pub rgs_pruned: Option<String>,
    pub lsp_address: Option<String>,
    pub lsp_node_id: Option<String>,
    pub lsp_peer: Option<String>,
    pub lsps2_token_required: bool,
}

fn ldk_node_id<'a>(report: &'a Report, network: &str) -> Option<&'a str> {
    report
        .services
        .iter()
        .find(|s| s.kind == "ldk-server")?
        .networks
        .iter()
        .find(|(net, _)| net == network)?
        .1
        .iter()
        .find(|(k, _)| k == "node")?
        .1
        .get("node_id")
        .and_then(JsonValue::as_str)
}

/// Combines static client-facing endpoints from the manifest with live node IDs from the report.
pub fn resolve(entries: &[PairingEntry], report: &Report) -> Vec<ResolvedPairing> {
    entries
        .iter()
        .map(|entry| {
            let lsp_node_id = ldk_node_id(report, &entry.network).map(str::to_owned);
            let lsp_peer = match (&lsp_node_id, &entry.lsp_address) {
                (Some(id), Some(addr)) => Some(format!("{id}@{addr}")),
                _ => None,
            };
            ResolvedPairing {
                network: entry.network.clone(),
                esplora: entry.esplora.clone(),
                vss: entry.vss.clone(),
                rgs: entry.rgs.clone(),
                rgs_pruned: entry.rgs_pruned.clone(),
                lsp_address: entry.lsp_address.clone(),
                lsp_node_id,
                lsp_peer,
                lsps2_token_required: entry.lsps2_token_required,
            }
        })
        .collect()
}

/// Copy-pasteable `KEY=VALUE` client pairing lines, without a trailing newline.
pub fn render_text(entries: &[ResolvedPairing]) -> String {
    if entries.is_empty() {
        return "No client-facing endpoints enabled.".to_owned();
    }
    let blocks: Vec<String> = entries
        .iter()
        .map(|entry| {
            let mut lines = vec![format!("# {}", entry.network)];
            for (key, value) in [
                ("ESPLORA_URL", &entry.esplora),
                ("VSS_URL", &entry.vss),
                ("RGS_URL", &entry.rgs),
                ("RGS_PRUNED_URL", &entry.rgs_pruned),
                ("LSP_NODE_ID", &entry.lsp_node_id),
                ("LSP_ADDRESS", &entry.lsp_address),
                ("LSP_PEER", &entry.lsp_peer),
            ] {
                if let Some(v) = value {
                    lines.push(format!("{key}={v}"));
                }
            }
            if entry.rgs_pruned.is_some() {
                lines.push(
                    "# Note: RGS_PRUNED_URL is the bounded stream for memory-limited clients; switching a client with a persisted network graph between RGS_URL and RGS_PRUNED_URL requires resetting its saved graph to 0."
                        .to_owned(),
                );
            }
            if entry.lsps2_token_required {
                lines.push(
                    "# Note: LSPS2 token authentication is enabled (lsps2.requireTokenFile); clients must also configure the LSPS2 token out of band (not shown here)."
                        .to_owned(),
                );
            }
            lines.join("\n")
        })
        .collect();
    blocks.join("\n\n")
}

fn opt_str(value: &Option<String>) -> JsonValue {
    value.as_ref().map_or(JsonValue::Null, string)
}

/// The `--pairing --json` output, without a trailing newline.
pub fn render_json(entries: &[ResolvedPairing], healthy: bool) -> String {
    let items = entries
        .iter()
        .map(|entry| {
            object([
                ("network", string(&entry.network)),
                ("esplora", opt_str(&entry.esplora)),
                ("vss", opt_str(&entry.vss)),
                ("rgs", opt_str(&entry.rgs)),
                ("rgs_pruned", opt_str(&entry.rgs_pruned)),
                ("lsp_address", opt_str(&entry.lsp_address)),
                ("lsp_node_id", opt_str(&entry.lsp_node_id)),
                ("lsp_peer", opt_str(&entry.lsp_peer)),
                (
                    "lsps2_token_required",
                    JsonValue::Bool(entry.lsps2_token_required),
                ),
            ])
        })
        .collect();
    format_json(&object([
        ("healthy", JsonValue::Bool(healthy)),
        ("pairing", JsonValue::Array(items)),
    ]))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::verdict::Networks;

    fn report_with_node(network: &str, node_id: &str) -> Report {
        Report {
            units: vec![],
            checks: vec![],
            services: vec![Networks {
                kind: "ldk-server".into(),
                networks: vec![(
                    network.into(),
                    vec![(
                        "node".into(),
                        object([
                            ("node_id", string(node_id)),
                            ("best_block_height", JsonValue::Int(100)),
                        ]),
                    )],
                )],
            }],
            wireguard_routes: None,
        }
    }

    #[test]
    fn resolves_proxied_and_direct_with_live_node_id() {
        let node_id = "02".to_owned() + &"ab".repeat(32);
        let entries = vec![
            PairingEntry {
                network: "mainnet".into(),
                esplora: Some("https://esplora.example.test".into()),
                vss: Some("https://vss.example.test/vss".into()),
                rgs: Some("https://rgs.example.test/snapshot/v2".into()),
                rgs_pruned: Some("https://rgs.example.test/snapshot/v2/pruned".into()),
                lsp_address: None,
                lsps2_token_required: false,
            },
            PairingEntry {
                network: "mutinynet".into(),
                esplora: Some("http://[::1]:3003".into()),
                vss: Some("http://[::1]:38080/vss".into()),
                rgs: Some("http://[::1]:38011/snapshot/v2".into()),
                rgs_pruned: None,
                lsp_address: Some("[2001:db8::1]:39735".into()),
                lsps2_token_required: false,
            },
        ];
        let report = report_with_node("mutinynet", &node_id);
        let resolved = resolve(&entries, &report);

        assert_eq!(resolved[0].lsp_node_id, None);
        assert_eq!(resolved[0].lsp_peer, None);
        assert_eq!(resolved[1].lsp_node_id.as_deref(), Some(node_id.as_str()));
        assert_eq!(
            resolved[1].lsp_peer.as_deref(),
            Some(format!("{node_id}@[2001:db8::1]:39735").as_str())
        );

        let text = render_text(&resolved);
        assert_eq!(
            text,
            format!(
                "# mainnet\n\
                 ESPLORA_URL=https://esplora.example.test\n\
                 VSS_URL=https://vss.example.test/vss\n\
                 RGS_URL=https://rgs.example.test/snapshot/v2\n\
                 RGS_PRUNED_URL=https://rgs.example.test/snapshot/v2/pruned\n\
                 # Note: RGS_PRUNED_URL is the bounded stream for memory-limited clients; switching a client with a persisted network graph between RGS_URL and RGS_PRUNED_URL requires resetting its saved graph to 0.\n\
                 \n\
                 # mutinynet\n\
                 ESPLORA_URL=http://[::1]:3003\n\
                 VSS_URL=http://[::1]:38080/vss\n\
                 RGS_URL=http://[::1]:38011/snapshot/v2\n\
                 LSP_NODE_ID={node_id}\n\
                 LSP_ADDRESS=[2001:db8::1]:39735\n\
                 LSP_PEER={node_id}@[2001:db8::1]:39735"
            )
        );

        let json = render_json(&resolved, true);
        let parsed = JsonValue::parse(&json).expect("valid json");
        assert_eq!(parsed.get("healthy"), Some(&JsonValue::Bool(true)));
        let list = parsed
            .get("pairing")
            .and_then(JsonValue::as_array)
            .expect("pairing array");
        assert_eq!(list.len(), 2);
        assert_eq!(
            list[0].get("esplora").and_then(JsonValue::as_str),
            Some("https://esplora.example.test")
        );
        assert_eq!(
            list[0].get("rgs_pruned").and_then(JsonValue::as_str),
            Some("https://rgs.example.test/snapshot/v2/pruned")
        );
        assert_eq!(list[0].get("lsp_peer"), Some(&JsonValue::Null));
        assert_eq!(list[1].get("rgs_pruned"), Some(&JsonValue::Null));
        assert_eq!(
            list[1].get("lsp_peer").and_then(JsonValue::as_str),
            Some(format!("{node_id}@[2001:db8::1]:39735").as_str())
        );
    }

    #[test]
    fn omits_node_id_and_peer_when_ldk_query_failed() {
        let entries = vec![PairingEntry {
            network: "regtest".into(),
            esplora: Some("http://127.0.0.1:3002".into()),
            vss: Some("http://127.0.0.1:28080/vss".into()),
            rgs: None,
            rgs_pruned: None,
            lsp_address: Some("127.0.0.1:19735".into()),
            lsps2_token_required: true,
        }];
        let report = Report {
            units: vec![],
            checks: vec![],
            services: vec![Networks {
                kind: "ldk-server".into(),
                networks: vec![(
                    "regtest".into(),
                    vec![(
                        "node".into(),
                        object([("error", string("permission denied"))]),
                    )],
                )],
            }],
            wireguard_routes: None,
        };
        let resolved = resolve(&entries, &report);
        assert_eq!(resolved[0].lsp_node_id, None);
        assert_eq!(resolved[0].lsp_peer, None);
        assert!(resolved[0].lsps2_token_required);
        let text = render_text(&resolved);
        assert!(!text.contains("LSP_NODE_ID"));
        assert!(!text.contains("LSP_PEER"));
        assert!(text.contains("LSP_ADDRESS=127.0.0.1:19735"));
        assert!(text.contains("# Note: LSPS2 token authentication is enabled"));
        let parsed = JsonValue::parse(&render_json(&resolved, true)).expect("valid json");
        let list = parsed
            .get("pairing")
            .and_then(JsonValue::as_array)
            .expect("pairing array");
        assert_eq!(
            list[0].get("lsps2_token_required"),
            Some(&JsonValue::Bool(true))
        );
    }

    #[test]
    fn empty_pairing_renders_clear_message_and_empty_json_array() {
        assert_eq!(render_text(&[]), "No client-facing endpoints enabled.");
        let parsed = JsonValue::parse(&render_json(&[], false)).expect("valid json");
        assert_eq!(parsed.get("healthy"), Some(&JsonValue::Bool(false)));
        assert_eq!(parsed.get("pairing"), Some(&JsonValue::Array(vec![])));
    }
}
