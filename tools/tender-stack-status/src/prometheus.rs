//! Spec: specs/deployment-and-bootstrap.md: the report as Prometheus text exposition 0.0.4.

use std::fmt::Write as _;

use tender_stack_core::json::JsonValue;

use crate::verdict::{Details, Report};

#[derive(Debug, Clone, Copy)]
enum Value {
    Number,
    Flag,
    MillisAsSeconds,
}

#[derive(Debug, Clone, Copy)]
enum MetricValue {
    Int(i128),
    MillisAsSeconds(i128),
}

impl MetricValue {
    fn write_to(self, out: &mut String) {
        match self {
            Self::Int(n) => {
                let _ = write!(out, "{n}");
            }
            Self::MillisAsSeconds(ms) => {
                let secs = ms / 1000;
                let frac = ms % 1000;
                if frac == 0 {
                    let _ = write!(out, "{secs}");
                } else {
                    let _ = write!(out, "{secs}.{frac:03}");
                }
            }
        }
    }
}

/// A gauge read from one kind's details: the fact at `path`, omitted unless it has `value`'s type.
struct Fact {
    name: &'static str,
    help: &'static str,
    kind: &'static str,
    path: &'static [&'static str],
    value: Value,
}

const fn number(
    name: &'static str,
    help: &'static str,
    kind: &'static str,
    path: &'static [&'static str],
) -> Fact {
    Fact {
        name,
        help,
        kind,
        path,
        value: Value::Number,
    }
}

const FACTS: [Fact; 45] = [
    number(
        "tender_stack_bitcoind_blocks",
        "Blocks bitcoind has validated.",
        "bitcoind",
        &["blocks"],
    ),
    number(
        "tender_stack_bitcoind_headers",
        "Headers bitcoind has.",
        "bitcoind",
        &["headers"],
    ),
    Fact {
        name: "tender_stack_bitcoind_ibd",
        help: "1 during initial block download.",
        kind: "bitcoind",
        path: &["initial_block_download"],
        value: Value::Flag,
    },
    number(
        "tender_stack_esplora_tip_height",
        "Esplora's tip height.",
        "esplora",
        &["tip_height"],
    ),
    number(
        "tender_stack_rgs_update_timestamp_seconds",
        "Unix time of the last RGS update.",
        "rgs",
        &["update_time"],
    ),
    number(
        "tender_stack_rgs_age_seconds",
        "Seconds since the last RGS update.",
        "rgs",
        &["age_seconds"],
    ),
    Fact {
        name: "tender_stack_rgs_dual_endpoints",
        help: "1 when RGS publishes both unpruned (/snapshot/v2) and pruned (/snapshot/v2/pruned) snapshots.",
        kind: "rgs",
        path: &["snapshot_stats", "dual_endpoints"],
        value: Value::Flag,
    },
    number(
        "tender_stack_rgs_channels_kept",
        "Channels kept in the latest RGS pruned snapshot (or unpruned snapshot when pruning is disabled).",
        "rgs",
        &["snapshot_stats", "kept_channels"],
    ),
    number(
        "tender_stack_rgs_channels_candidate",
        "Bidirectional candidate channels considered for the latest RGS snapshot.",
        "rgs",
        &["snapshot_stats", "candidate_channels"],
    ),
    number(
        "tender_stack_rgs_nodes_kept",
        "Distinct nodes kept in the latest RGS pruned snapshot (or unpruned snapshot when pruning is disabled).",
        "rgs",
        &["snapshot_stats", "kept_nodes"],
    ),
    number(
        "tender_stack_rgs_nodes_candidate",
        "Distinct candidate nodes considered for the latest RGS snapshot.",
        "rgs",
        &["snapshot_stats", "candidate_nodes"],
    ),
    number(
        "tender_stack_rgs_pinned_nodes",
        "Configured RGS pinned node count.",
        "rgs",
        &["snapshot_stats", "pinned_nodes_count"],
    ),
    number(
        "tender_stack_rgs_pinned_channels",
        "Pinned channels kept in the latest RGS pruned snapshot (0 when pruning is disabled).",
        "rgs",
        &["snapshot_stats", "pinned_channels"],
    ),
    number(
        "tender_stack_rgs_channels_entered_7d",
        "Channels entering the RGS pruned set over the trailing 7 days.",
        "rgs",
        &["snapshot_stats", "entered_channels_7d"],
    ),
    number(
        "tender_stack_rgs_channels_evicted_7d",
        "Channels evicted from the RGS pruned set over the trailing 7 days.",
        "rgs",
        &["snapshot_stats", "evicted_channels_7d"],
    ),
    number(
        "tender_stack_rgs_nodes_entered_7d",
        "Nodes entering the RGS pruned set over the trailing 7 days.",
        "rgs",
        &["snapshot_stats", "entered_nodes_7d"],
    ),
    number(
        "tender_stack_rgs_nodes_evicted_7d",
        "Nodes evicted from the RGS pruned set over the trailing 7 days.",
        "rgs",
        &["snapshot_stats", "evicted_nodes_7d"],
    ),
    Fact {
        name: "tender_stack_rgs_utxo_check_degraded",
        help: "1 when the latest RGS UTXO spentness check degraded (preflight/genesis failure, sweep error, backfill/refresh transport error, or mass-spend breaker trip).",
        kind: "rgs",
        path: &["utxo_check_stats", "utxo_check_degraded"],
        value: Value::Flag,
    },
    Fact {
        name: "tender_stack_rgs_utxo_mass_spend_breaker_tripped",
        help: "1 when the RGS UTXO mass-spend breaker withheld new absences for the latest sweep.",
        kind: "rgs",
        path: &["utxo_check_stats", "utxo_mass_spend_breaker_tripped"],
        value: Value::Flag,
    },
    number(
        "tender_stack_rgs_utxo_breaker_observed_absent",
        "Eligible channels newly observed absent in the latest RGS UTXO sweep when the breaker tripped.",
        "rgs",
        &["utxo_check_stats", "utxo_breaker_observed_absent"],
    ),
    number(
        "tender_stack_rgs_utxo_excluded_channels",
        "Channels currently excluded from /snapshot/v2/pruned by RGS UTXO spentness checking.",
        "rgs",
        &["utxo_check_stats", "utxo_excluded_channels"],
    ),
    number(
        "tender_stack_rgs_utxo_absent_grace_channels",
        "Channels observed absent but still eligible inside the RGS UTXO exclusion grace window.",
        "rgs",
        &["utxo_check_stats", "utxo_absent_grace_channels"],
    ),
    number(
        "tender_stack_rgs_utxo_unchecked_channels",
        "Backfilled channels awaiting their first RGS /rest/getutxos/ check.",
        "rgs",
        &["utxo_check_stats", "utxo_unchecked_channels"],
    ),
    number(
        "tender_stack_rgs_utxo_needs_backfill_channels",
        "Candidate channels awaiting funding-txid backfill for RGS UTXO spentness checking.",
        "rgs",
        &["utxo_check_stats", "utxo_needs_backfill_channels"],
    ),
    number(
        "tender_stack_rgs_utxo_requests",
        "REST requests issued during the latest RGS UTXO spentness check cycle.",
        "rgs",
        &["utxo_check_stats", "utxo_requests"],
    ),
    number(
        "tender_stack_rgs_utxo_backfill_blocks",
        "Blocks fetched for funding-txid backfill during the latest RGS UTXO spentness check cycle.",
        "rgs",
        &["utxo_check_stats", "utxo_backfill_blocks"],
    ),
    number(
        "tender_stack_rgs_utxo_txid_refresh_blocks",
        "Blocks fetched for txid refresh before exclusion during the latest RGS UTXO spentness check cycle.",
        "rgs",
        &["utxo_check_stats", "utxo_txid_refresh_blocks"],
    ),
    Fact {
        name: "tender_stack_rgs_utxo_check_duration_seconds",
        help: "Duration in seconds of the latest RGS UTXO spentness check cycle.",
        kind: "rgs",
        path: &["utxo_check_stats", "utxo_check_duration_ms"],
        value: Value::MillisAsSeconds,
    },
    number(
        "tender_stack_rgs_utxo_last_tip_height",
        "Chain tip height observed during the latest RGS UTXO spentness check cycle.",
        "rgs",
        &["utxo_check_stats", "utxo_last_tip_height"],
    ),
    number(
        "tender_stack_vss_backup_status_code",
        "pgBackRest's stanza status code, 0 when ok.",
        "vss-server",
        &["backup", "status_code"],
    ),
    number(
        "tender_stack_vss_last_backup_timestamp_seconds",
        "Unix time the latest backup stopped.",
        "vss-server",
        &["backup", "last", "stopped"],
    ),
    number(
        "tender_stack_ldk_best_block_height",
        "LDK Server's best block height.",
        "ldk-server",
        &["node", "best_block_height"],
    ),
    number(
        "tender_stack_ldk_channels",
        "Channels LDK Server lists.",
        "ldk-server",
        &["channels", "count"],
    ),
    number(
        "tender_stack_ldk_onchain_balance_sats",
        "Total on-chain balance.",
        "ldk-server",
        &["balances", "total_onchain_balance_sats"],
    ),
    number(
        "tender_stack_ldk_spendable_onchain_balance_sats",
        "Spendable on-chain balance.",
        "ldk-server",
        &["balances", "spendable_onchain_balance_sats"],
    ),
    number(
        "tender_stack_ldk_anchor_reserve_sats",
        "On-chain reserve for anchor channels.",
        "ldk-server",
        &["balances", "total_anchor_channels_reserve_sats"],
    ),
    number(
        "tender_stack_ldk_lightning_balance_sats",
        "Total Lightning balance.",
        "ldk-server",
        &["balances", "total_lightning_balance_sats"],
    ),
    number(
        "tender_stack_lsps2_confirmed_utxo_count",
        "Confirmed unlocked funding coins available for LSPS2.",
        "ldk-server",
        &["funding_coins", "confirmed_unlocked_count"],
    ),
    number(
        "tender_stack_lsps2_confirmed_utxo_total_sats",
        "Total satoshis in confirmed unlocked funding coins.",
        "ldk-server",
        &["funding_coins", "confirmed_unlocked_sats"],
    ),
    number(
        "tender_stack_lsps2_confirmed_utxo_largest_sats",
        "Largest confirmed unlocked funding coin in satoshis.",
        "ldk-server",
        &["funding_coins", "confirmed_unlocked_largest_sats"],
    ),
    number(
        "tender_stack_lsps2_unconfirmed_change_sats",
        "Unlocked unconfirmed internal change in satoshis.",
        "ldk-server",
        &["funding_coins", "unconfirmed_change_sats"],
    ),
    number(
        "tender_stack_lsps2_active_buy_reservations",
        "Active LSPS2 buy reservations.",
        "ldk-server",
        &["funding_coins", "active_lsps2_buy_reservations_count"],
    ),
    number(
        "tender_stack_lsps2_pending_split_age_blocks",
        "Age in blocks of an in-flight self-split transaction.",
        "ldk-server",
        &["funding_coins", "pending_self_split_age_blocks"],
    ),
    number(
        "tender_stack_lsps2_signed_splice_age_secs",
        "Age in seconds of the oldest signed LSPS2 splice awaiting negotiation completion.",
        "ldk-server",
        &[
            "funding_coins",
            "oldest_signed_unnegotiated_splice_age_secs",
        ],
    ),
    Fact {
        name: "tender_stack_lsps2_utxo_pool_blocked",
        help: "1 when the latest UTXO pool check was blocked by fees, budget, reserves, or coin sizes.",
        kind: "ldk-server",
        path: &["utxo_pool", "blocked"],
        value: Value::Flag,
    },
];

type Labels<'a> = Vec<(&'static str, &'a str)>;
type Sample<'a> = (Labels<'a>, MetricValue);

fn label_value(text: &str) -> String {
    text.replace('\\', r"\\")
        .replace('"', r#"\""#)
        .replace('\n', r"\n")
}

/// Writes nothing for a family without series.
fn family(out: &mut String, name: &str, help: &str, series: &[Sample]) {
    if series.is_empty() {
        return;
    }
    let _ = writeln!(out, "# HELP {name} {help}\n# TYPE {name} gauge");
    for (labels, value) in series {
        out.push_str(name);
        if !labels.is_empty() {
            let pairs: Vec<String> = labels
                .iter()
                .map(|(key, text)| format!("{key}=\"{}\"", label_value(text)))
                .collect();
            let _ = write!(out, "{{{}}}", pairs.join(","));
        }
        out.push(' ');
        value.write_to(out);
        out.push('\n');
    }
}

fn fact(details: &Details, path: &[&str], value: Value) -> Option<MetricValue> {
    let (first, rest) = path.split_first()?;
    let top = details.iter().find(|(key, _)| key == first).map(|(_, v)| v);
    let found = rest.iter().try_fold(top?, |v, key| v.get(key))?;
    match (value, found) {
        (Value::Number, JsonValue::Int(n)) => Some(MetricValue::Int(*n)),
        (Value::Flag, JsonValue::Bool(b)) => Some(MetricValue::Int(i128::from(*b))),
        (Value::MillisAsSeconds, JsonValue::Int(n)) if *n >= 0 => {
            Some(MetricValue::MillisAsSeconds(*n))
        }
        _ => None,
    }
}

/// The metrics, without a trailing newline. `collected_at` is in Unix seconds.
///
/// Labels are `unit`, `kind`, `network` and `timer` alone: no other text from the report is written.
pub fn render(report: &Report, collected_at: i64) -> String {
    let mut out = String::new();
    family(
        &mut out,
        "tender_stack_healthy",
        "1 when every unit and check is healthy.",
        &[(Vec::new(), MetricValue::Int(report.healthy().into()))],
    );
    family(
        &mut out,
        "tender_stack_status_scrape_timestamp_seconds",
        "Unix time the report was collected.",
        &[(Vec::new(), MetricValue::Int(collected_at.into()))],
    );
    let units: Vec<Sample> = report
        .units
        .iter()
        .map(|u| {
            let (kind, network) = u
                .service
                .as_ref()
                .map_or(("helper", ""), |s| (s.kind.name(), s.network.as_str()));
            let labels = vec![
                ("unit", u.unit.as_str()),
                ("kind", kind),
                ("network", network),
            ];
            (labels, MetricValue::Int(u.reason.is_none().into()))
        })
        .collect();
    family(
        &mut out,
        "tender_stack_unit_healthy",
        "1 when the unit is healthy.",
        &units,
    );
    let checks: Vec<Sample> = report
        .checks
        .iter()
        .map(|c| {
            let labels = vec![("unit", c.unit.as_str()), ("timer", c.timer.as_str())];
            (labels, MetricValue::Int(c.verdict.is_healthy().into()))
        })
        .collect();
    family(
        &mut out,
        "tender_stack_check_healthy",
        "1 when the check is healthy.",
        &checks,
    );
    for wanted in &FACTS {
        let series: Vec<Sample> = report
            .services
            .iter()
            .filter(|s| s.kind == wanted.kind)
            .flat_map(|s| &s.networks)
            .filter_map(|(network, details)| {
                let value = fact(details, wanted.path, wanted.value)?;
                Some((vec![("network", network.as_str())], value))
            })
            .collect();
        family(&mut out, wanted.name, wanted.help, &series);
    }
    out.truncate(out.trim_end_matches('\n').len());
    out
}

#[cfg(test)]
mod tests;
