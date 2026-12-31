//! Spec: specs/deployment-and-bootstrap.md: pure data model, parsers, argv builders, and formatters for `tender-stack utxo-pool`.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use tender_stack_core::json::{Json, JsonValue};

use crate::{DirectTarget, Error, Mode};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SkipReason {
    SufficientUtxos,
    PendingSplitInFlight,
    FeeRateExceedsCap,
    TotalFeeExceedsCap,
    DailyFeeBudgetExceeded,
    ReservePreservationBlocksSplit,
    InsufficientOversizedCoins,
    LastConfirmedCoinProtected,
    Other(String),
}

impl SkipReason {
    pub fn parse(raw: &str) -> Self {
        match raw {
            "SufficientUtxos" => Self::SufficientUtxos,
            "PendingSplitInFlight" => Self::PendingSplitInFlight,
            "FeeRateExceedsCap" => Self::FeeRateExceedsCap,
            "TotalFeeExceedsCap" => Self::TotalFeeExceedsCap,
            "DailyFeeBudgetExceeded" => Self::DailyFeeBudgetExceeded,
            "ReservePreservationBlocksSplit" => Self::ReservePreservationBlocksSplit,
            "InsufficientOversizedCoins" => Self::InsufficientOversizedCoins,
            "LastConfirmedCoinProtected" => Self::LastConfirmedCoinProtected,
            other => Self::Other(other.to_owned()),
        }
    }

    pub fn as_str(&self) -> &str {
        match self {
            Self::SufficientUtxos => "SufficientUtxos",
            Self::PendingSplitInFlight => "PendingSplitInFlight",
            Self::FeeRateExceedsCap => "FeeRateExceedsCap",
            Self::TotalFeeExceedsCap => "TotalFeeExceedsCap",
            Self::DailyFeeBudgetExceeded => "DailyFeeBudgetExceeded",
            Self::ReservePreservationBlocksSplit => "ReservePreservationBlocksSplit",
            Self::InsufficientOversizedCoins => "InsufficientOversizedCoins",
            Self::LastConfirmedCoinProtected => "LastConfirmedCoinProtected",
            Self::Other(s) => s.as_str(),
        }
    }

    pub fn is_blocked(&self) -> bool {
        matches!(
            self,
            Self::ReservePreservationBlocksSplit
                | Self::LastConfirmedCoinProtected
                | Self::InsufficientOversizedCoins
                | Self::FeeRateExceedsCap
                | Self::TotalFeeExceedsCap
                | Self::DailyFeeBudgetExceeded
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FundingCoins {
    pub confirmed_unlocked_sats: u64,
    pub confirmed_unlocked_count: u64,
    pub confirmed_unlocked_largest_sats: u64,
    pub confirmed_unlocked_count_at_least_min: Option<u64>,
    pub splittable_oversized_count: Option<u64>,
    pub unconfirmed_change_sats: u64,
    pub total_anchor_channels_reserve_sats: u64,
    pub active_lsps2_buy_reservations_count: u64,
    pub active_lsps2_buy_reservations_sats: u64,
    pub onchain_payment_fee_rate_sat_per_kwu: u64,
    pub pending_self_split_txid: Option<String>,
    pub pending_self_split_age_blocks: Option<u64>,
    pub pending_self_split_age_secs: Option<u64>,
    pub rolling_24h_split_fees_sats: u64,
    pub oldest_signed_unnegotiated_splice_age_secs: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SplitOutcome {
    Broadcast {
        txid: String,
        outputs_created: u64,
        eligible_outputs_created: u64,
        inputs_consumed: u64,
        fee_sats: u64,
        fee_rate_sat_per_kwu: u64,
        confirmed_utxos_before: u64,
        used_last_coin_opt_in: bool,
    },
    DryRun {
        outputs_created: u64,
        eligible_outputs_created: u64,
        inputs_consumed: u64,
        fee_sats: u64,
        fee_rate_sat_per_kwu: u64,
        confirmed_utxos_before: u64,
        used_last_coin_opt_in: bool,
    },
    Skipped {
        dry_run: bool,
        reason: SkipReason,
        detail: String,
        confirmed_utxos_before: u64,
    },
}

impl SplitOutcome {
    pub fn outcome_name(&self) -> &'static str {
        match self {
            Self::Broadcast { .. } => "broadcast",
            Self::DryRun { .. } => "dry_run",
            Self::Skipped { .. } => "skipped",
        }
    }

    pub fn is_blocked(&self) -> bool {
        match self {
            Self::Skipped { reason, .. } => reason.is_blocked(),
            Self::Broadcast { .. } | Self::DryRun { .. } => false,
        }
    }
}

/// Validates `--base-url` so callers never hit `ldk-server-client`'s double `https://` prepending.
pub fn validate_base_url(url: &str) -> Result<(), Error> {
    if url.is_empty() || url.chars().any(char::is_whitespace) {
        return Err(Error::InvalidBaseUrl {
            detail: "--base-url must be a non-empty host:port without whitespace",
        });
    }
    if url.contains("://") {
        return Err(Error::InvalidBaseUrl {
            detail: "--base-url takes host:port without http:// or https:// (ldk-server-cli adds https:// itself)",
        });
    }
    Ok(())
}

pub fn resolve_manifest_cli(
    path: &Path,
    text: &str,
    requested_network: Option<&str>,
) -> Result<(String, PathBuf), Error> {
    let root = JsonValue::parse(text).map_err(|e| Error::ManifestInvalid {
        path: path.to_owned(),
        detail: e.to_string(),
    })?;
    let daemons = root
        .get("daemons")
        .and_then(JsonValue::as_array)
        .ok_or_else(|| Error::ManifestInvalid {
            path: path.to_owned(),
            detail: "daemons is missing or not an array".into(),
        })?;
    let mut servers: Vec<(String, PathBuf)> = Vec::new();
    for (idx, daemon) in daemons.iter().enumerate() {
        if daemon.get("kind").and_then(JsonValue::as_str) != Some("ldk-server") {
            continue;
        }
        let network = daemon
            .get("network")
            .and_then(JsonValue::as_str)
            .ok_or_else(|| Error::ManifestInvalid {
                path: path.to_owned(),
                detail: format!("daemons[{idx}].network is missing or not a string"),
            })?;
        let cli = daemon
            .get("cli")
            .and_then(JsonValue::as_str)
            .ok_or_else(|| Error::ManifestInvalid {
                path: path.to_owned(),
                detail: format!("daemons[{idx}].cli is missing or not a string"),
            })?;
        servers.push((network.to_owned(), PathBuf::from(cli)));
    }
    if servers.is_empty() {
        return Err(Error::NoLdkServer {
            path: path.to_owned(),
        });
    }
    match requested_network {
        Some(wanted) => servers
            .iter()
            .find(|(net, _)| net == wanted)
            .cloned()
            .ok_or_else(|| Error::UnknownNetwork {
                path: path.to_owned(),
                requested: wanted.to_owned(),
                available: servers.into_iter().map(|(net, _)| net).collect(),
            }),
        None if servers.len() == 1 => Ok(servers.into_iter().next().unwrap()),
        None => Err(Error::AmbiguousNetwork {
            path: path.to_owned(),
            networks: servers.into_iter().map(|(net, _)| net).collect(),
        }),
    }
}

/// Never passes `--macaroon` (only `--macaroon-file`) so credentials stay off argv.
pub fn build_cli_args(target: &DirectTarget, mode: &Mode) -> (PathBuf, Vec<OsString>) {
    let mut args = Vec::new();
    if let Some(url) = &target.base_url {
        args.push(OsString::from("--base-url"));
        args.push(OsString::from(url));
    }
    if let Some(path) = &target.macaroon_file {
        args.push(OsString::from("--macaroon-file"));
        args.push(path.as_os_str().to_owned());
    }
    if let Some(path) = &target.tls_cert {
        args.push(OsString::from("--tls-cert"));
        args.push(path.as_os_str().to_owned());
    }
    if let Some(path) = &target.config {
        args.push(OsString::from("--config"));
        args.push(path.as_os_str().to_owned());
    }
    let cli_bin = target.cli_bin.clone();

    match mode {
        Mode::Inspect { min_utxo_sats } => {
            args.push(OsString::from("get-funding-coins"));
            if let Some(min_sats) = min_utxo_sats {
                args.push(OsString::from("--min-utxo-sats"));
                args.push(OsString::from(min_sats.to_string()));
            }
        }
        Mode::Split {
            dry_run,
            max_fee_rate_sat_per_vb,
            max_total_fee_sats,
            max_outputs,
            ..
        } => {
            args.push(OsString::from("split-utxos"));
            if *dry_run {
                args.push(OsString::from("--dry-run"));
            }
            if let Some(rate) = max_fee_rate_sat_per_vb {
                args.push(OsString::from("--max-fee-rate-sat-per-vb"));
                args.push(OsString::from(rate.to_string()));
            }
            if let Some(fee) = max_total_fee_sats {
                args.push(OsString::from("--max-total-fee-sats"));
                args.push(OsString::from(fee.to_string()));
            }
            if let Some(outputs) = max_outputs {
                args.push(OsString::from("--max-outputs"));
                args.push(OsString::from(outputs.to_string()));
            }
        }
    }

    (cli_bin, args)
}

fn req_u64(v: &JsonValue, key: &str) -> Result<u64, String> {
    v.get(key)
        .and_then(JsonValue::as_u64)
        .ok_or_else(|| format!("{key} is missing or not an unsigned integer"))
}

fn req_bool(v: &JsonValue, key: &str) -> Result<bool, String> {
    v.get(key)
        .and_then(JsonValue::as_bool)
        .ok_or_else(|| format!("{key} is missing or not a boolean"))
}

fn opt_u64(v: &JsonValue, key: &str) -> Result<Option<u64>, String> {
    match v.get(key) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(present) => present
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("{key} is not an unsigned integer")),
    }
}

fn opt_str(v: &JsonValue, key: &str) -> Result<Option<String>, String> {
    match v.get(key) {
        None | Some(JsonValue::Null) => Ok(None),
        Some(present) => present
            .as_str()
            .map(|s| Some(s.to_owned()))
            .ok_or_else(|| format!("{key} is not a string")),
    }
}

pub fn parse_funding_coins(value: &JsonValue) -> Result<FundingCoins, String> {
    Ok(FundingCoins {
        confirmed_unlocked_sats: req_u64(value, "confirmed_unlocked_sats")?,
        confirmed_unlocked_count: req_u64(value, "confirmed_unlocked_count")?,
        confirmed_unlocked_largest_sats: req_u64(value, "confirmed_unlocked_largest_sats")?,
        confirmed_unlocked_count_at_least_min: opt_u64(
            value,
            "confirmed_unlocked_count_at_least_min",
        )?,
        splittable_oversized_count: opt_u64(value, "splittable_oversized_count")?,
        unconfirmed_change_sats: req_u64(value, "unconfirmed_change_sats")?,
        total_anchor_channels_reserve_sats: req_u64(value, "total_anchor_channels_reserve_sats")?,
        active_lsps2_buy_reservations_count: req_u64(value, "active_lsps2_buy_reservations_count")?,
        active_lsps2_buy_reservations_sats: req_u64(value, "active_lsps2_buy_reservations_sats")?,
        onchain_payment_fee_rate_sat_per_kwu: req_u64(
            value,
            "onchain_payment_fee_rate_sat_per_kwu",
        )?,
        pending_self_split_txid: opt_str(value, "pending_self_split_txid")?,
        pending_self_split_age_blocks: opt_u64(value, "pending_self_split_age_blocks")?,
        pending_self_split_age_secs: opt_u64(value, "pending_self_split_age_secs")?,
        rolling_24h_split_fees_sats: req_u64(value, "rolling_24h_split_fees_sats")?,
        oldest_signed_unnegotiated_splice_age_secs: opt_u64(
            value,
            "oldest_signed_unnegotiated_splice_age_secs",
        )?,
    })
}

pub fn parse_split_outcome(value: &JsonValue) -> Result<SplitOutcome, String> {
    let dry_run = req_bool(value, "dry_run")?;
    let skipped = req_bool(value, "skipped")?;
    let confirmed_utxos_before = req_u64(value, "confirmed_utxos_before")?;

    if skipped {
        let reason_str = opt_str(value, "skip_reason")?
            .ok_or_else(|| "skip_reason is missing while skipped is true".to_owned())?;
        let detail = opt_str(value, "detail")?.unwrap_or_default();
        return Ok(SplitOutcome::Skipped {
            dry_run,
            reason: SkipReason::parse(&reason_str),
            detail,
            confirmed_utxos_before,
        });
    }

    let outputs_created = req_u64(value, "outputs_created")?;
    let eligible_outputs_created = req_u64(value, "eligible_outputs_created")?;
    let inputs_consumed = req_u64(value, "inputs_consumed")?;
    let fee_sats = req_u64(value, "fee_sats")?;
    let fee_rate_sat_per_kwu = req_u64(value, "fee_rate_sat_per_kwu")?;
    let used_last_coin_opt_in = req_bool(value, "used_last_coin_opt_in")?;

    if dry_run {
        Ok(SplitOutcome::DryRun {
            outputs_created,
            eligible_outputs_created,
            inputs_consumed,
            fee_sats,
            fee_rate_sat_per_kwu,
            confirmed_utxos_before,
            used_last_coin_opt_in,
        })
    } else {
        let txid = opt_str(value, "txid")?
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "txid is missing on broadcast split outcome".to_owned())?;
        Ok(SplitOutcome::Broadcast {
            txid,
            outputs_created,
            eligible_outputs_created,
            inputs_consumed,
            fee_sats,
            fee_rate_sat_per_kwu,
            confirmed_utxos_before,
            used_last_coin_opt_in,
        })
    }
}

fn opt_json_u64(value: Option<u64>) -> Json {
    value.map_or(Json::Null, Json::Int)
}

fn opt_json_str(value: Option<&str>) -> Json {
    value.map_or(Json::Null, |s| Json::String(s.to_owned()))
}

fn format_sat_per_vb(sat_per_kwu: u64) -> String {
    let whole = sat_per_kwu / 250;
    let tenths = ((sat_per_kwu % 250) * 10 + 125) / 250;
    if tenths == 10 {
        format!("{}.0", whole + 1)
    } else {
        format!("{whole}.{tenths}")
    }
}

pub fn render_inspect_text(coins: &FundingCoins) -> String {
    let mut lines = vec![
        format!(
            "Confirmed unlocked: {} coins, {} sat (largest: {} sat)",
            coins.confirmed_unlocked_count,
            coins.confirmed_unlocked_sats,
            coins.confirmed_unlocked_largest_sats
        ),
        format!("Unconfirmed change: {} sat", coins.unconfirmed_change_sats),
        format!(
            "Anchor reserve: {} sat",
            coins.total_anchor_channels_reserve_sats
        ),
        format!(
            "Active LSPS2 buy reservations: {} ({} sat)",
            coins.active_lsps2_buy_reservations_count, coins.active_lsps2_buy_reservations_sats
        ),
        format!(
            "On-chain fee rate: {} sat/kWu ({} sat/vB)",
            coins.onchain_payment_fee_rate_sat_per_kwu,
            format_sat_per_vb(coins.onchain_payment_fee_rate_sat_per_kwu)
        ),
        format!(
            "Rolling 24h split fees: {} sat",
            coins.rolling_24h_split_fees_sats
        ),
    ];
    if let Some(at_least) = coins.confirmed_unlocked_count_at_least_min {
        let oversized = coins.splittable_oversized_count.unwrap_or(0);
        lines.push(format!(
            "Coins at or above threshold: {at_least} (oversized: {oversized})"
        ));
    }
    match &coins.pending_self_split_txid {
        Some(txid) => {
            let blocks = coins.pending_self_split_age_blocks.unwrap_or(0);
            let secs = coins.pending_self_split_age_secs.unwrap_or(0);
            lines.push(format!(
                "Pending self-split: {txid} (age: {blocks} blocks, {secs} s)"
            ));
        }
        None => lines.push("Pending self-split: none".to_owned()),
    }
    match coins.oldest_signed_unnegotiated_splice_age_secs {
        Some(secs) => lines.push(format!("Oldest signed unnegotiated splice: {secs} s")),
        None => lines.push("Oldest signed unnegotiated splice: none".to_owned()),
    }
    lines.join("\n")
}

pub fn render_inspect_json(coins: &FundingCoins) -> String {
    Json::Object(vec![
        ("ok", Json::Bool(true)),
        ("mode", Json::String("inspect".into())),
        (
            "funding_coins",
            Json::Object(vec![
                (
                    "confirmed_unlocked_sats",
                    Json::Int(coins.confirmed_unlocked_sats),
                ),
                (
                    "confirmed_unlocked_count",
                    Json::Int(coins.confirmed_unlocked_count),
                ),
                (
                    "confirmed_unlocked_largest_sats",
                    Json::Int(coins.confirmed_unlocked_largest_sats),
                ),
                (
                    "confirmed_unlocked_count_at_least_min",
                    opt_json_u64(coins.confirmed_unlocked_count_at_least_min),
                ),
                (
                    "splittable_oversized_count",
                    opt_json_u64(coins.splittable_oversized_count),
                ),
                (
                    "unconfirmed_change_sats",
                    Json::Int(coins.unconfirmed_change_sats),
                ),
                (
                    "total_anchor_channels_reserve_sats",
                    Json::Int(coins.total_anchor_channels_reserve_sats),
                ),
                (
                    "active_lsps2_buy_reservations_count",
                    Json::Int(coins.active_lsps2_buy_reservations_count),
                ),
                (
                    "active_lsps2_buy_reservations_sats",
                    Json::Int(coins.active_lsps2_buy_reservations_sats),
                ),
                (
                    "onchain_payment_fee_rate_sat_per_kwu",
                    Json::Int(coins.onchain_payment_fee_rate_sat_per_kwu),
                ),
                (
                    "pending_self_split_txid",
                    opt_json_str(coins.pending_self_split_txid.as_deref()),
                ),
                (
                    "pending_self_split_age_blocks",
                    opt_json_u64(coins.pending_self_split_age_blocks),
                ),
                (
                    "pending_self_split_age_secs",
                    opt_json_u64(coins.pending_self_split_age_secs),
                ),
                (
                    "rolling_24h_split_fees_sats",
                    Json::Int(coins.rolling_24h_split_fees_sats),
                ),
                (
                    "oldest_signed_unnegotiated_splice_age_secs",
                    opt_json_u64(coins.oldest_signed_unnegotiated_splice_age_secs),
                ),
            ]),
        ),
    ])
    .to_string()
}

pub fn render_split_text(outcome: &SplitOutcome) -> String {
    match outcome {
        SplitOutcome::Broadcast {
            txid,
            outputs_created,
            eligible_outputs_created,
            inputs_consumed,
            fee_sats,
            fee_rate_sat_per_kwu,
            confirmed_utxos_before,
            used_last_coin_opt_in,
        } => {
            let mut lines = vec![
                format!("BROADCAST: self-split transaction {txid}"),
                format!(
                    "Inputs consumed: {inputs_consumed} confirmed coin(s) (confirmed before: {confirmed_utxos_before})"
                ),
                format!(
                    "Outputs created: {outputs_created} total ({eligible_outputs_created} >= target), fee: {fee_sats} sat ({fee_rate_sat_per_kwu} sat/kWu, {} sat/vB)",
                    format_sat_per_vb(*fee_rate_sat_per_kwu)
                ),
            ];
            if *used_last_coin_opt_in {
                lines.push(
                    "Note: used allow_split_last_confirmed_coin opt-in (temporary confirmed anchor-reserve gap until 1 confirmation)."
                        .to_owned(),
                );
            }
            lines.join("\n")
        }
        SplitOutcome::DryRun {
            outputs_created,
            eligible_outputs_created,
            inputs_consumed,
            fee_sats,
            fee_rate_sat_per_kwu,
            confirmed_utxos_before,
            used_last_coin_opt_in,
        } => {
            let mut lines = vec![
                format!(
                    "DRY RUN (no transaction signed or broadcast): would split {inputs_consumed} confirmed coin(s) (confirmed before: {confirmed_utxos_before})"
                ),
                format!(
                    "Planned outputs: {outputs_created} total ({eligible_outputs_created} >= target), estimated fee: {fee_sats} sat ({fee_rate_sat_per_kwu} sat/kWu, {} sat/vB)",
                    format_sat_per_vb(*fee_rate_sat_per_kwu)
                ),
            ];
            if *used_last_coin_opt_in {
                lines.push(
                    "Note: would use allow_split_last_confirmed_coin opt-in (temporary confirmed anchor-reserve gap until 1 confirmation)."
                        .to_owned(),
                );
            }
            lines.push("Re-run without --dry-run to sign and broadcast.".to_owned());
            lines.join("\n")
        }
        SplitOutcome::Skipped {
            dry_run,
            reason,
            detail,
            confirmed_utxos_before,
        } => {
            let prefix = if *dry_run {
                "DRY RUN (no transaction signed or broadcast) - SKIPPED"
            } else {
                "SKIPPED"
            };
            let suffix = if detail.is_empty() {
                String::new()
            } else {
                format!(": {detail}")
            };
            let mut lines = vec![
                format!("{prefix} ({}){suffix}", reason.as_str()),
                format!("Confirmed unlocked before check: {confirmed_utxos_before}"),
            ];
            if matches!(reason, SkipReason::InsufficientOversizedCoins) {
                lines.push(
                    "Status: this run could not replenish the pool; deposit a larger confirmed coin or lower target_utxo_sats."
                        .to_owned(),
                );
            } else if reason.is_blocked() {
                lines.push("Status: this run could not replenish the pool.".to_owned());
            }
            lines.join("\n")
        }
    }
}

fn outcome_fields(outcome: &SplitOutcome) -> Vec<(&'static str, Json)> {
    match outcome {
        SplitOutcome::Broadcast {
            txid,
            outputs_created,
            eligible_outputs_created,
            inputs_consumed,
            fee_sats,
            fee_rate_sat_per_kwu,
            confirmed_utxos_before,
            used_last_coin_opt_in,
        } => vec![
            ("outcome", Json::String("broadcast".into())),
            ("dry_run", Json::Bool(false)),
            ("skipped", Json::Bool(false)),
            ("skip_reason", Json::Null),
            ("detail", Json::Null),
            ("blocked", Json::Bool(false)),
            ("txid", Json::String(txid.clone())),
            ("outputs_created", Json::Int(*outputs_created)),
            (
                "eligible_outputs_created",
                Json::Int(*eligible_outputs_created),
            ),
            ("inputs_consumed", Json::Int(*inputs_consumed)),
            ("fee_sats", Json::Int(*fee_sats)),
            ("fee_rate_sat_per_kwu", Json::Int(*fee_rate_sat_per_kwu)),
            ("confirmed_utxos_before", Json::Int(*confirmed_utxos_before)),
            ("used_last_coin_opt_in", Json::Bool(*used_last_coin_opt_in)),
        ],
        SplitOutcome::DryRun {
            outputs_created,
            eligible_outputs_created,
            inputs_consumed,
            fee_sats,
            fee_rate_sat_per_kwu,
            confirmed_utxos_before,
            used_last_coin_opt_in,
        } => vec![
            ("outcome", Json::String("dry_run".into())),
            ("dry_run", Json::Bool(true)),
            ("skipped", Json::Bool(false)),
            ("skip_reason", Json::Null),
            ("detail", Json::Null),
            ("blocked", Json::Bool(false)),
            ("txid", Json::Null),
            ("outputs_created", Json::Int(*outputs_created)),
            (
                "eligible_outputs_created",
                Json::Int(*eligible_outputs_created),
            ),
            ("inputs_consumed", Json::Int(*inputs_consumed)),
            ("fee_sats", Json::Int(*fee_sats)),
            ("fee_rate_sat_per_kwu", Json::Int(*fee_rate_sat_per_kwu)),
            ("confirmed_utxos_before", Json::Int(*confirmed_utxos_before)),
            ("used_last_coin_opt_in", Json::Bool(*used_last_coin_opt_in)),
        ],
        SplitOutcome::Skipped {
            dry_run,
            reason,
            detail,
            confirmed_utxos_before,
        } => vec![
            ("outcome", Json::String("skipped".into())),
            ("dry_run", Json::Bool(*dry_run)),
            ("skipped", Json::Bool(true)),
            ("skip_reason", Json::String(reason.as_str().to_owned())),
            ("detail", Json::String(detail.clone())),
            ("blocked", Json::Bool(reason.is_blocked())),
            ("txid", Json::Null),
            ("outputs_created", Json::Int(0)),
            ("eligible_outputs_created", Json::Int(0)),
            ("inputs_consumed", Json::Int(0)),
            ("fee_sats", Json::Int(0)),
            ("fee_rate_sat_per_kwu", Json::Int(0)),
            ("confirmed_utxos_before", Json::Int(*confirmed_utxos_before)),
            ("used_last_coin_opt_in", Json::Bool(false)),
        ],
    }
}

pub fn render_split_json(outcome: &SplitOutcome) -> String {
    let mut members = vec![
        ("ok", Json::Bool(true)),
        ("mode", Json::String("split".into())),
    ];
    members.extend(outcome_fields(outcome));
    Json::Object(members).to_string()
}

/// Picks the first `Error` stderr line, else the first non-setlocale warning line, else the first non-empty line.
pub fn select_error_line(raw_stderr: &str) -> Option<&str> {
    let mut first_non_empty = None;
    let mut first_non_locale = None;
    for line in raw_stderr.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if first_non_empty.is_none() {
            first_non_empty = Some(trimmed);
        }
        if trimmed.starts_with("Error") {
            return Some(trimmed);
        }
        if first_non_locale.is_none() && !trimmed.contains("warning: setlocale:") {
            first_non_locale = Some(trimmed);
        }
    }
    first_non_locale.or(first_non_empty)
}

/// Classifies whether a non-zero exit during a live split may have broadcast a transaction;
/// must be called on raw stderr before any fallback to stdout or placeholder text.
pub fn exit_may_have_broadcast(live_split: bool, code: i32, raw_stderr: &str) -> bool {
    if !live_split {
        return false;
    }
    let Some(first) = select_error_line(raw_stderr) else {
        return true;
    };
    if first.starts_with("Error (Invalid Request):")
        || first.starts_with("Error (Authentication Error):")
        || first.starts_with("Error (Permission Denied):")
    {
        return false;
    }
    if matches!(code, 1 | 2) && !first.starts_with("Error") && !raw_stderr.contains("panicked at") {
        return false;
    }
    true
}

/// Includes `"outcome"` when a split completed before a `--status-file` write failed.
pub fn render_error_json(error: &Error) -> String {
    let kind = error.kind_code();
    let mut members = vec![
        ("ok", Json::Bool(false)),
        ("error_kind", Json::String(kind.to_owned())),
        ("may_have_broadcast", Json::Bool(error.may_have_broadcast())),
    ];
    if let Some(outcome) = error.outcome() {
        members.push(("outcome", Json::Object(outcome_fields(outcome))));
    }
    members.push((
        "errors",
        Json::Array(vec![Json::Object(vec![
            ("code", Json::String(kind.to_owned())),
            ("message", Json::String(error.to_string())),
        ])]),
    ));
    Json::Object(members).to_string()
}

pub const STATUS_FILE_VERSION: u64 = 1;

/// Non-secret JSON written to `--status-file` (`last-run.json`) for `tender-stack status`.
pub fn status_file_json(outcome: &SplitOutcome, timestamp_unix_secs: u64) -> String {
    let mut members = vec![
        ("version", Json::Int(STATUS_FILE_VERSION)),
        ("timestamp_unix_secs", Json::Int(timestamp_unix_secs)),
    ];
    members.extend(outcome_fields(outcome));
    Json::Object(members).to_string()
}

#[cfg(test)]
mod tests;
