//! Spec: specs/deployment-and-bootstrap.md: what a run prints.

use std::fmt::Write as _;

use tender_stack_core::json::Json;

use crate::engine::{Pause, Report, Stage, StageStatus};
use crate::error::RunError;
use crate::manifest::Manifest;
use crate::observe::Balances;
use crate::state::PeerState;

fn text(s: impl Into<String>) -> Json {
    Json::String(s.into())
}

fn optional<T>(value: Option<T>, json: impl FnOnce(T) -> Json) -> Json {
    value.map_or(Json::Null, json)
}

fn texts(items: &[&str]) -> Json {
    Json::Array(items.iter().map(|s| text(*s)).collect())
}

fn pause_fields(pause: &Pause) -> Vec<(&'static str, Json)> {
    let peer = |pubkey: &str| ("pubkey", text(pubkey));
    match pause {
        Pause::ServicesUnhealthy { units } => {
            vec![("units", Json::Array(units.iter().map(text).collect()))]
        }
        Pause::BitcoindSyncing { chain, detail } => vec![
            ("blocks", optional(*chain, |c| Json::Int(c.blocks))),
            ("headers", optional(*chain, |c| Json::Int(c.headers))),
            (
                "initial_block_download",
                optional(*chain, |c| Json::Bool(c.initial_block_download)),
            ),
            ("detail", optional(detail.as_ref(), text)),
        ],
        Pause::LdkServerSyncing {
            node_height,
            bitcoind_height,
            detail,
        } => vec![
            ("node_height", optional(*node_height, Json::Int)),
            ("bitcoind_height", Json::Int(*bitcoind_height)),
            ("detail", optional(detail.as_ref(), text)),
        ],
        Pause::SeedBackupRequired => vec![],
        Pause::PeerClosing { pubkey }
        | Pause::AwaitingConfirmations { pubkey }
        | Pause::ChannelUnannouncedMismatch { pubkey }
        | Pause::AwaitingAnnouncementConfirmations { pubkey }
        | Pause::PeerOffline { pubkey }
        | Pause::PeerPreviouslyClosed { pubkey } => vec![peer(pubkey)],
        Pause::BlockedBelowPeerMin {
            pubkey,
            capacity_sats,
            observed_min_sats,
            kind,
            last_rejection,
        } => vec![
            peer(pubkey),
            ("capacity_sats", Json::Int(*capacity_sats)),
            ("observed_min_sats", Json::Int(*observed_min_sats)),
            ("kind", text(kind.as_str())),
            ("last_rejection", text(last_rejection)),
        ],
        Pause::PeerRejected {
            pubkey,
            last_rejection,
        } => vec![peer(pubkey), ("last_rejection", text(last_rejection))],
        Pause::OpenFailed { pubkey, failure } => {
            vec![peer(pubkey), ("failure", text(failure))]
        }
        Pause::OpenTimedOut {
            pubkey,
            user_channel_id,
        } => vec![
            peer(pubkey),
            ("user_channel_id", optional(user_channel_id.as_ref(), text)),
        ],
        Pause::OpenOutcomeUnknown { pubkey, detail } => {
            vec![peer(pubkey), ("detail", optional(detail.as_ref(), text))]
        }
        Pause::AwaitingFunds {
            deposit_address,
            spendable_sats,
            needed_sats,
            shortfall_sats,
            additional_anchor_reserve_sats,
            lsps2_ceiling_sats,
        } => vec![
            ("deposit_address", text(deposit_address)),
            ("spendable_sats", Json::Int(*spendable_sats)),
            ("needed_sats", Json::Int(*needed_sats)),
            ("shortfall_sats", Json::Int(*shortfall_sats)),
            (
                "additional_anchor_reserve_sats",
                Json::Int(*additional_anchor_reserve_sats),
            ),
            (
                "lsps2_ceiling_sats",
                optional(*lsps2_ceiling_sats, Json::Int),
            ),
        ],
        Pause::PeerConnectFailed {
            pubkey,
            failure,
            attempts,
        } => vec![
            peer(pubkey),
            ("failure", text(failure)),
            ("attempts", Json::Int(u64::from(*attempts))),
        ],
    }
}

/// What the operator does about a pause.
fn next_steps(manifest: &Manifest, pause: &Pause) -> Vec<String> {
    let cli = manifest
        .node
        .as_ref()
        .map_or_else(String::new, |n| n.cli.display().to_string());
    let retry = |pubkey: &str| format!("then rerun with --retry-peer {pubkey}");
    match pause {
        Pause::ServicesUnhealthy { units } => vec![format!(
            "wait, or read why with `journalctl -u {}`",
            units.join(" -u ")
        )],
        Pause::BitcoindSyncing { .. } | Pause::LdkServerSyncing { .. } => {
            vec!["wait for the chain to sync, or rerun with --watch".into()]
        }
        Pause::SeedBackupRequired => {
            let export = manifest
                .node
                .as_ref()
                .map_or_else(String::new, |n| n.export_seed.display().to_string());
            vec![
                format!("back up the node's seed: pipe `{export}` into an encryption tool and keep the result off this host"),
                "then rerun with --confirm-seed-backup".into(),
            ]
        }
        Pause::PeerClosing { .. } => vec![
            "wait for the close to finish; take the peer out of tender-stack.toml, or rerun with --reopen-peer once it is gone".into(),
        ],
        Pause::AwaitingConfirmations { .. } | Pause::AwaitingAnnouncementConfirmations { .. } => {
            vec!["wait for blocks, or rerun with --watch".into()]
        }
        Pause::ChannelUnannouncedMismatch { .. } => vec![
            "the channel is unannounced: set announce = false for the peer, or close the channel".into(),
        ],
        Pause::PeerOffline { .. } => vec!["wait for the peer to come back".into()],
        Pause::BlockedBelowPeerMin { pubkey, .. } => vec![
            "raise the peer's capacity_sats in tender-stack.toml above its minimum and redeploy".into(),
            format!("or, if the peer changed its minimum, rerun with --retry-peer {pubkey}"),
        ],
        Pause::PeerRejected { pubkey, .. } | Pause::OpenFailed { pubkey, .. } => {
            vec!["remove the cause".into(), retry(pubkey)]
        }
        Pause::OpenTimedOut { pubkey, .. } | Pause::OpenOutcomeUnknown { pubkey, .. } => vec![
            format!("check `{cli} list-channels` and the node's log: a funded channel is adopted on the next run"),
            format!("if none will appear, rerun with --retry-peer {pubkey}"),
        ],
        Pause::PeerPreviouslyClosed { pubkey } => vec![format!(
            "to open again rerun with --reopen-peer {pubkey}, or take the peer out of tender-stack.toml"
        )],
        Pause::AwaitingFunds {
            deposit_address,
            shortfall_sats,
            ..
        } => vec![format!(
            "send at least {shortfall_sats} sat to {deposit_address} and wait for it to confirm"
        )],
        Pause::PeerConnectFailed { .. } => vec!["check the peer's address".into()],
    }
}

fn unverified(report: &Report) -> &'static [&'static str] {
    if verified(report) {
        &["lsps2_jit_open", "inbound_liquidity"]
    } else {
        &[]
    }
}

fn verified(report: &Report) -> bool {
    report.stages.contains(&(Stage::Verify, StageStatus::Done))
}

fn balances_json(b: Balances) -> Json {
    Json::Object(vec![
        (
            "total_onchain_balance_sats",
            Json::Int(b.total_onchain_balance_sats),
        ),
        (
            "spendable_onchain_balance_sats",
            Json::Int(b.spendable_onchain_balance_sats),
        ),
        (
            "total_anchor_channels_reserve_sats",
            Json::Int(b.total_anchor_channels_reserve_sats),
        ),
        (
            "total_lightning_balance_sats",
            Json::Int(b.total_lightning_balance_sats),
        ),
    ])
}

/// The LSPS2 schedule beside what the wallet can fund of it.
fn lsps2_json(manifest: &Manifest, report: &Report) -> Json {
    let lsps2 = manifest.node.as_ref().and_then(|n| n.lsps2);
    let (Some(lsps2), Some(balances), true) = (lsps2, report.balances, verified(report)) else {
        return Json::Null;
    };
    Json::Object(vec![
        ("advertise_service", Json::Bool(lsps2.advertise_service)),
        ("opening_fee_ppm", Json::Int(lsps2.opening_fee_ppm)),
        (
            "min_opening_fee_msat",
            Json::Int(lsps2.min_opening_fee_msat),
        ),
        (
            "min_payment_size_msat",
            Json::Int(lsps2.min_payment_size_msat),
        ),
        (
            "max_payment_size_msat",
            Json::Int(lsps2.max_payment_size_msat),
        ),
        (
            "over_provisioning_ppm",
            Json::Int(lsps2.over_provisioning_ppm),
        ),
        ("lsps2_ceiling_sats", Json::Int(lsps2.ceiling_sats())),
        (
            "spendable_onchain_balance_sats",
            Json::Int(balances.spendable_onchain_balance_sats),
        ),
    ])
}

fn status(report: &Report) -> &'static str {
    if report.pause.is_some() {
        "paused"
    } else {
        "ready"
    }
}

pub fn json(manifest: &Manifest, report: &Report) -> Json {
    let stages = report
        .stages
        .iter()
        .map(|(stage, status)| (stage.as_str(), text(status.as_str())));
    let pause = optional(report.pause.as_ref(), |pause| {
        let mut members = vec![
            ("reason", text(pause.reason())),
            ("stage", text(pause.stage().as_str())),
        ];
        members.extend(pause_fields(pause));
        Json::Object(members)
    });
    let peers = report.peers.iter().map(|(peer, state)| {
        let mut members = vec![
            ("pubkey", text(&peer.pubkey)),
            ("capacity_sats", Json::Int(peer.capacity_sats)),
            ("announce", Json::Bool(peer.announce)),
            ("state", text(state.name())),
        ];
        members.extend(state.fields());
        Json::Object(members)
    });
    let steps = report
        .pause
        .as_ref()
        .map_or_else(Vec::new, |p| next_steps(manifest, p));
    Json::Object(vec![
        ("ok", Json::Bool(true)),
        ("status", text(status(report))),
        ("profile", text(manifest.profile.as_str())),
        ("network", text(manifest.network.as_str())),
        ("node_id", optional(report.node_id.as_ref(), text)),
        ("stages", Json::Object(stages.collect())),
        ("pause", pause),
        ("peers", Json::Array(peers.collect())),
        ("balances", optional(report.balances, balances_json)),
        ("lsps2", lsps2_json(manifest, report)),
        ("unverified", texts(unverified(report))),
        (
            "next_steps",
            Json::Array(steps.into_iter().map(Json::String).collect()),
        ),
    ])
}

pub fn human(manifest: &Manifest, report: &Report) -> String {
    let mut out = status(report).to_owned();
    if let Some(pause) = &report.pause {
        let _ = write!(out, ": {}", pause.reason());
        for (key, value) in pause_fields(pause) {
            match value {
                Json::Null => {}
                Json::String(s) => {
                    let _ = write!(out, "\n  {key}: {s}");
                }
                other => {
                    let _ = write!(out, "\n  {key}: {other}");
                }
            }
        }
    }
    out.push_str("\nstages:");
    for (stage, status) in report.stages {
        let _ = write!(out, " {stage}={status}");
    }
    for (peer, state) in &report.peers {
        let _ = write!(out, "\npeer {}: {}", peer.pubkey, state.name());
    }
    let unverified = unverified(report);
    if !unverified.is_empty() {
        let _ = write!(out, "\nnot verified: {}", unverified.join(", "));
    }
    for step in report.pause.iter().flat_map(|p| next_steps(manifest, p)) {
        let _ = write!(out, "\nnext: {step}");
    }
    out
}

/// What `--watch` prints a new line for. Block heights moving during a sync do not count.
pub fn transition(report: &Report) -> (Option<Pause>, Vec<PeerState>) {
    let pause = report.pause.clone().map(|pause| match pause {
        Pause::BitcoindSyncing { .. } => Pause::BitcoindSyncing {
            chain: None,
            detail: None,
        },
        Pause::LdkServerSyncing { .. } => Pause::LdkServerSyncing {
            node_height: None,
            bitcoind_height: 0,
            detail: None,
        },
        other => other,
    });
    (pause, report.peers.iter().map(|(_, s)| s.clone()).collect())
}

pub fn error_json(error: &RunError) -> Json {
    Json::Object(vec![
        ("ok", Json::Bool(false)),
        ("status", text("error")),
        ("error_kind", text(error.kind().as_str())),
        (
            "errors",
            Json::Array(vec![Json::Object(vec![
                ("code", text(error.code())),
                ("message", text(error.to_string())),
            ])]),
        ),
    ])
}
