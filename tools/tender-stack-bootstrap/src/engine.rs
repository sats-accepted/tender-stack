//! Spec: specs/deployment-and-bootstrap.md: the stages, and what each observation does to the saved state.
//! Every effect goes through [`Effects`], so the rules here run without a host.

use std::collections::BTreeSet;

use tender_stack_core::keyword_enum;
use tender_stack_core::types::ProfileKind;

use crate::error::RunError;
use crate::manifest::{Manifest, Node, Peer};
use crate::observe::{Balances, ChainInfo, Channel, NodeInfo, ServiceStatus};
use crate::outcome::{ConnectOutcome, OpenOutcome};
use crate::rejection::{MinKind, printable};
use crate::state::{FundingFloor, PeerState, State};

/// What the engine asks of the host.
pub trait Effects {
    fn service_status(&mut self) -> Result<ServiceStatus, RunError>;
    fn chain_info(&mut self) -> Result<ChainInfo, RunError>;
    fn node_info(&mut self) -> Result<NodeInfo, RunError>;
    fn channels(&mut self) -> Result<Vec<Channel>, RunError>;
    fn balances(&mut self) -> Result<Balances, RunError>;
    fn new_address(&mut self) -> Result<String, RunError>;
    fn connect(&mut self, peer: &Peer) -> ConnectOutcome;
    fn open(&mut self, peer: &Peer) -> OpenOutcome;
    fn now(&mut self) -> String;
    fn save(&mut self, state: &State) -> Result<(), RunError>;
}

keyword_enum!(
    /// In the order they are checked.
    Stage {
        Sync => "sync",
        Seed => "seed",
        Channels => "channels",
        Fund => "fund",
        Verify => "verify",
    }
);

keyword_enum!(StageStatus {
    Done => "done",
    Paused => "paused",
    Pending => "pending",
    Skipped => "skipped",
});

/// Why a run stops short of ready.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Pause {
    ServicesUnhealthy {
        units: Vec<String>,
    },
    BitcoindSyncing {
        chain: Option<ChainInfo>,
        detail: Option<String>,
    },
    LdkServerSyncing {
        node_height: Option<u64>,
        bitcoind_height: u64,
        detail: Option<String>,
    },
    SeedBackupRequired,
    PeerClosing {
        pubkey: String,
    },
    AwaitingConfirmations {
        pubkey: String,
    },
    ChannelUnannouncedMismatch {
        pubkey: String,
    },
    AwaitingAnnouncementConfirmations {
        pubkey: String,
    },
    PeerOffline {
        pubkey: String,
    },
    BlockedBelowPeerMin {
        pubkey: String,
        capacity_sats: u64,
        observed_min_sats: u64,
        kind: MinKind,
        last_rejection: String,
    },
    PeerRejected {
        pubkey: String,
        last_rejection: String,
    },
    OpenFailed {
        pubkey: String,
        failure: String,
    },
    OpenTimedOut {
        pubkey: String,
        user_channel_id: Option<String>,
    },
    /// `detail` is what the run that asked saw; a later run has none.
    OpenOutcomeUnknown {
        pubkey: String,
        detail: Option<String>,
    },
    PeerPreviouslyClosed {
        pubkey: String,
    },
    AwaitingFunds {
        deposit_address: String,
        spendable_sats: u64,
        needed_sats: u64,
        shortfall_sats: u64,
        additional_anchor_reserve_sats: u64,
        lsps2_ceiling_sats: Option<u64>,
    },
    PeerConnectFailed {
        pubkey: String,
        failure: String,
        attempts: u32,
    },
}

impl Pause {
    pub fn reason(&self) -> &'static str {
        match self {
            Self::ServicesUnhealthy { .. } => "services_unhealthy",
            Self::BitcoindSyncing { .. } => "bitcoind_syncing",
            Self::LdkServerSyncing { .. } => "ldk_server_syncing",
            Self::SeedBackupRequired => "seed_backup_required",
            Self::PeerClosing { .. } => "peer_closing",
            Self::AwaitingConfirmations { .. } => "awaiting_confirmations",
            Self::ChannelUnannouncedMismatch { .. } => "channel_unannounced_mismatch",
            Self::AwaitingAnnouncementConfirmations { .. } => "awaiting_announcement_confirmations",
            Self::PeerOffline { .. } => "peer_offline",
            Self::BlockedBelowPeerMin { .. } => "blocked_below_peer_min",
            Self::PeerRejected { .. } => "peer_rejected",
            Self::OpenFailed { .. } => "open_failed",
            Self::OpenTimedOut { .. } => "open_timed_out",
            Self::OpenOutcomeUnknown { .. } => "open_outcome_unknown",
            Self::PeerPreviouslyClosed { .. } => "peer_previously_closed",
            Self::AwaitingFunds { .. } => "awaiting_funds",
            Self::PeerConnectFailed { .. } => "peer_connect_failed",
        }
    }

    pub fn stage(&self) -> Stage {
        match self {
            Self::ServicesUnhealthy { .. }
            | Self::BitcoindSyncing { .. }
            | Self::LdkServerSyncing { .. } => Stage::Sync,
            Self::SeedBackupRequired => Stage::Seed,
            Self::AwaitingFunds { .. } => Stage::Fund,
            _ => Stage::Channels,
        }
    }

    /// Whether `--watch` waits it out. The others need the operator.
    pub fn polls(&self) -> bool {
        matches!(
            self,
            Self::ServicesUnhealthy { .. }
                | Self::BitcoindSyncing { .. }
                | Self::LdkServerSyncing { .. }
                | Self::AwaitingConfirmations { .. }
                | Self::AwaitingAnnouncementConfirmations { .. }
                | Self::PeerOffline { .. }
                | Self::AwaitingFunds { .. }
                | Self::PeerConnectFailed { .. }
        )
    }

    /// Precedence among the pauses of the channels stage, the first one lowest.
    fn rank(&self) -> u8 {
        match self {
            Self::PeerClosing { .. } => 0,
            Self::AwaitingConfirmations { .. } => 1,
            Self::ChannelUnannouncedMismatch { .. } => 2,
            Self::AwaitingAnnouncementConfirmations { .. } => 3,
            Self::PeerOffline { .. } => 4,
            Self::BlockedBelowPeerMin { .. } => 5,
            Self::PeerRejected { .. } => 6,
            Self::OpenFailed { .. } => 7,
            Self::OpenTimedOut { .. } => 8,
            Self::OpenOutcomeUnknown { .. } => 9,
            _ => 10,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Report {
    pub stages: [(Stage, StageStatus); 5],
    pub pause: Option<Pause>,
    pub node_id: Option<String>,
    pub balances: Option<Balances>,
    pub peers: Vec<(Peer, PeerState)>,
}

/// What a run keeps between its ticks and never saves.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Run {
    pub watch: bool,
    pub fee_buffer_sats: u64,
    /// The peer last failed to connect to, and how often in a row.
    connect_failures: Option<(String, u32)>,
}

/// The retries `--watch` gives a peer whose connection fails.
pub const CONNECT_RETRIES: u32 = 3;

impl Run {
    pub fn new(watch: bool, fee_buffer_sats: u64) -> Self {
        Self {
            watch,
            fee_buffer_sats,
            connect_failures: None,
        }
    }
}

/// The flags applied once, before the first tick.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Startup {
    pub confirm_seed_backup: bool,
    pub retry: Vec<String>,
    pub reopen: Vec<String>,
}

fn usage(code: &'static str, message: String) -> RunError {
    RunError::Usage { code, message }
}

fn declared(manifest: &Manifest, flag: &str, pubkey: &str) -> Result<(), RunError> {
    if manifest.peers().iter().any(|p| p.pubkey == pubkey) {
        Ok(())
    } else {
        Err(usage(
            "unknown_peer",
            format!("{flag} {pubkey}: no [[peers]] entry has that node id"),
        ))
    }
}

fn outbound<'a>(channels: &'a [Channel], pubkey: &str) -> Vec<&'a Channel> {
    channels
        .iter()
        .filter(|c| c.is_outbound && c.counterparty == pubkey)
        .collect()
}

/// Applies the flags, all of them or none.
pub fn start<E: Effects>(
    manifest: &Manifest,
    startup: &Startup,
    state: &mut State,
    fx: &mut E,
) -> Result<(), RunError> {
    let mut next = state.clone();
    if startup.confirm_seed_backup && next.seed_confirmed_at.is_none() {
        next.seed_confirmed_at = Some(fx.now());
    }
    for pubkey in &startup.retry {
        declared(manifest, "--retry-peer", pubkey)?;
        match next.peer(pubkey) {
            PeerState::Opened { .. } => {
                return Err(usage(
                    "wrong_peer_state",
                    format!(
                        "--retry-peer {pubkey}: the peer's channel opened; once it is closed, use --reopen-peer"
                    ),
                ));
            }
            PeerState::Unopened => {
                return Err(usage(
                    "wrong_peer_state",
                    format!(
                        "--retry-peer {pubkey}: the peer is unopened, so there is nothing to retry"
                    ),
                ));
            }
            _ => next.set_peer(pubkey, PeerState::Unopened),
        }
    }
    if !startup.reopen.is_empty() {
        for pubkey in &startup.reopen {
            declared(manifest, "--reopen-peer", pubkey)?;
            if !matches!(next.peer(pubkey), PeerState::Opened { .. }) {
                let why = match next.peer(pubkey) {
                    PeerState::Unopened => "the peer is already unopened".to_owned(),
                    other => format!("the peer is {}, not opened; use --retry-peer", other.name()),
                };
                return Err(usage(
                    "wrong_peer_state",
                    format!("--reopen-peer {pubkey}: {why}"),
                ));
            }
        }
        let channels = fx.channels()?;
        for pubkey in &startup.reopen {
            if !outbound(&channels, pubkey).is_empty() {
                return Err(usage(
                    "channel_exists",
                    format!(
                        "--reopen-peer {pubkey}: an outbound channel to the peer is still live or closing"
                    ),
                ));
            }
            next.set_peer(pubkey, PeerState::Unopened);
        }
    }
    commit(state, next, fx)
}

fn commit<E: Effects>(state: &mut State, next: State, fx: &mut E) -> Result<(), RunError> {
    if *state != next {
        fx.save(&next)?;
        *state = next;
    }
    Ok(())
}

struct Synced {
    node_id: Option<String>,
}

fn sync<E: Effects>(manifest: &Manifest, fx: &mut E) -> Result<Result<Synced, Pause>, RunError> {
    let status = fx.service_status()?;
    let mut units = status.unhealthy();
    if manifest.node.is_some() {
        let node_unit = format!("ldk-server-{}.service", manifest.network);
        if !status.units.iter().any(|(unit, _)| *unit == node_unit) {
            units.push(node_unit);
        }
    }
    if !status.healthy || !units.is_empty() {
        return Ok(Err(Pause::ServicesUnhealthy { units }));
    }
    let chain = match fx.chain_info() {
        Ok(chain) => chain,
        Err(e) => {
            return Ok(Err(Pause::BitcoindSyncing {
                chain: None,
                detail: Some(e.to_string()),
            }));
        }
    };
    if chain.initial_block_download || chain.blocks != chain.headers {
        return Ok(Err(Pause::BitcoindSyncing {
            chain: Some(chain),
            detail: None,
        }));
    }
    if manifest.node.is_none() {
        return Ok(Ok(Synced { node_id: None }));
    }
    let syncing = |node_height, detail| Pause::LdkServerSyncing {
        node_height,
        bitcoind_height: chain.blocks,
        detail,
    };
    Ok(match fx.node_info() {
        Ok(info) if info.best_block_height.abs_diff(chain.blocks) <= 1 => Ok(Synced {
            node_id: Some(info.node_id),
        }),
        Ok(info) => Err(syncing(Some(info.best_block_height), None)),
        Err(e) => Err(syncing(None, Some(e.to_string()))),
    })
}

/// The first readiness check a live channel fails.
fn channel_pause(peer: &Peer, channel: &Channel) -> Option<Pause> {
    let pubkey = peer.pubkey.clone();
    if !channel.is_channel_ready || channel.confirmations < 1 {
        Some(Pause::AwaitingConfirmations { pubkey })
    } else if peer.announce && !channel.is_announced {
        Some(Pause::ChannelUnannouncedMismatch { pubkey })
    } else if peer.announce && channel.confirmations < 6 {
        Some(Pause::AwaitingAnnouncementConfirmations { pubkey })
    } else if !channel.is_usable {
        Some(Pause::PeerOffline { pubkey })
    } else {
        None
    }
}

/// What holds up `peer`, moving a minimum-blocked peer back to unopened once the capacity clears it.
fn peer_pause(peer: &Peer, channels: &[Channel], state: &mut State) -> Option<Pause> {
    let pubkey = peer.pubkey.clone();
    let live = outbound(channels, &peer.pubkey);
    if !live.is_empty() {
        if live.iter().any(|c| c.closing) {
            return Some(Pause::PeerClosing { pubkey });
        }
        let pauses: Vec<_> = live.iter().map(|c| channel_pause(peer, c)).collect();
        if pauses.iter().any(Option::is_none) {
            return None;
        }
        return pauses.into_iter().flatten().min_by_key(Pause::rank);
    }
    match state.peer(&peer.pubkey).clone() {
        PeerState::Unopened => None,
        PeerState::BlockedMin {
            rejected_capacity_sats,
            observed_min_sats,
            kind,
            last_rejection,
        } => {
            let capacity_sats = peer.capacity_sats;
            if capacity_sats <= rejected_capacity_sats || capacity_sats < observed_min_sats {
                Some(Pause::BlockedBelowPeerMin {
                    pubkey,
                    capacity_sats,
                    observed_min_sats,
                    kind,
                    last_rejection,
                })
            } else {
                state.set_peer(&peer.pubkey, PeerState::Unopened);
                None
            }
        }
        PeerState::Rejected { last_rejection, .. } => Some(Pause::PeerRejected {
            pubkey,
            last_rejection,
        }),
        PeerState::Failed { reason } => Some(Pause::OpenFailed {
            pubkey,
            failure: reason,
        }),
        PeerState::TimedOut { user_channel_id } => Some(Pause::OpenTimedOut {
            pubkey,
            user_channel_id,
        }),
        PeerState::Attempting { .. } => Some(Pause::OpenOutcomeUnknown {
            pubkey,
            detail: None,
        }),
        PeerState::Opened { .. } => Some(Pause::PeerPreviouslyClosed { pubkey }),
    }
}

/// Records every funded channel to a declared peer.
fn adopt(peers: &[Peer], channels: &[Channel], state: &mut State) {
    for peer in peers {
        let funded: Vec<_> = outbound(channels, &peer.pubkey)
            .into_iter()
            .filter_map(|c| Some((c.user_channel_id.clone(), c.funding_txo.clone()?)))
            .collect();
        let kept = match state.peer(&peer.pubkey) {
            PeerState::Opened {
                user_channel_id, ..
            } => funded.iter().find(|(id, _)| id == user_channel_id),
            _ => None,
        };
        if let Some((user_channel_id, funding_txo)) = kept.or(funded.first()).cloned() {
            state.set_peer(
                &peer.pubkey,
                PeerState::Opened {
                    user_channel_id,
                    funding_txo,
                },
            );
        }
    }
}

fn channels_stage(peers: &[Peer], channels: &[Channel], state: &mut State) -> Option<Pause> {
    adopt(peers, channels, state);
    // Taking a peer out of tender-stack.toml mid-open must not let a second open start.
    let removed = state
        .known_peers()
        .filter(|known| !peers.iter().any(|p| p.pubkey == *known))
        .find(|known| {
            outbound(channels, known)
                .iter()
                .any(|c| !c.is_channel_ready || c.confirmations < 1)
        })
        .map(|pubkey| Pause::AwaitingConfirmations {
            pubkey: pubkey.to_owned(),
        });
    let mut pauses: Vec<_> = removed.into_iter().collect();
    pauses.extend(peers.iter().filter_map(|p| peer_pause(p, channels, state)));
    pauses.into_iter().min_by_key(Pause::rank)
}

/// Counts a failed connection, and gives up outside `--watch` or past the retries.
fn connection_failed(run: &mut Run, peer: &Peer, failure: String) -> Result<Pause, RunError> {
    let attempts = match &run.connect_failures {
        Some((pubkey, earlier)) if *pubkey == peer.pubkey => earlier + 1,
        _ => 1,
    };
    run.connect_failures = Some((peer.pubkey.clone(), attempts));
    if !run.watch || attempts > CONNECT_RETRIES {
        return Err(RunError::PeerUnreachable {
            pubkey: peer.pubkey.clone(),
            attempts,
            reason: failure,
        });
    }
    Ok(Pause::PeerConnectFailed {
        pubkey: peer.pubkey.clone(),
        failure,
        attempts,
    })
}

struct Shortfall {
    spendable_sats: u64,
    needed_sats: u64,
    unopened: usize,
}

/// Pauses for a deposit, saving the address before it is shown.
fn awaiting_funds<E: Effects>(
    manifest: &Manifest,
    node: &Node,
    short: &Shortfall,
    state: &mut State,
    fx: &mut E,
) -> Result<Pause, RunError> {
    let deposit_address = match &state.deposit_address {
        Some(address) => address.clone(),
        None => fx.new_address()?,
    };
    let mut next = state.clone();
    next.deposit_address = Some(deposit_address.clone());
    commit(state, next, fx)?;
    Ok(Pause::AwaitingFunds {
        deposit_address,
        spendable_sats: short.spendable_sats,
        needed_sats: short.needed_sats,
        shortfall_sats: short.needed_sats.saturating_sub(short.spendable_sats),
        additional_anchor_reserve_sats: (short.unopened as u64)
            .saturating_mul(manifest.anchor_reserve_per_channel_sats),
        lsps2_ceiling_sats: node.lsps2.map(|l| l.ceiling_sats()),
    })
}

/// Funds and opens the first unopened peer. `None` once no peer is left to open.
fn fund_and_open<E: Effects>(
    manifest: &Manifest,
    node: &Node,
    channels: &[Channel],
    spendable_sats: u64,
    run: &mut Run,
    state: &mut State,
    fx: &mut E,
) -> Result<Option<Pause>, RunError> {
    let unopened: Vec<&Peer> = node
        .peers
        .iter()
        .filter(|p| *state.peer(&p.pubkey) == PeerState::Unopened)
        .filter(|p| outbound(channels, &p.pubkey).is_empty())
        .collect();
    let mut next = state.clone();
    let Some(&peer) = unopened.first() else {
        next.funding_floor = None;
        next.deposit_address = None;
        commit(state, next, fx)?;
        return Ok(None);
    };
    let set: BTreeSet<_> = unopened
        .iter()
        .map(|p| (p.pubkey.clone(), p.capacity_sats))
        .collect();
    if next
        .funding_floor
        .as_ref()
        .is_some_and(|f| f.unopened != set)
    {
        next.funding_floor = None;
    }
    let reserve = (unopened.len() as u64).saturating_mul(manifest.anchor_reserve_per_channel_sats);
    let base = unopened.iter().fold(reserve, |sum, p| {
        sum.saturating_add(p.capacity_sats)
            .saturating_add(run.fee_buffer_sats)
    });
    let needed_sats = next
        .funding_floor
        .as_ref()
        .map_or(base, |f| base.max(f.min_spendable_sats));
    let short = |needed_sats| Shortfall {
        spendable_sats,
        needed_sats,
        unopened: unopened.len(),
    };
    if spendable_sats < needed_sats {
        commit(state, next, fx)?;
        return awaiting_funds(manifest, node, &short(needed_sats), state, fx).map(Some);
    }
    next.deposit_address = None;
    next.funding_floor = None;
    commit(state, next, fx)?;

    // Connecting first keeps an offline peer from leaving an attempt of unknown outcome.
    if let ConnectOutcome::Failed { reason } = fx.connect(peer) {
        return connection_failed(run, peer, reason).map(Some);
    }
    let mut next = state.clone();
    next.set_peer(
        &peer.pubkey,
        PeerState::Attempting {
            started_at: fx.now(),
        },
    );
    commit(state, next, fx)?;

    let outcome = fx.open(peer);
    if !matches!(outcome, OpenOutcome::PeerDisconnected { .. }) {
        run.connect_failures = None;
    }
    let pubkey = peer.pubkey.clone();
    let capacity_sats = peer.capacity_sats;
    let mut next = state.clone();
    let (peer_state, pause) = match outcome {
        OpenOutcome::BroadcastPending {
            user_channel_id,
            funding_txo,
        } => (
            PeerState::Opened {
                user_channel_id,
                funding_txo,
            },
            Pause::AwaitingConfirmations { pubkey },
        ),
        OpenOutcome::CounterpartyMinRejected {
            observed_min_sats,
            kind,
            peer_msg,
        } => (
            PeerState::BlockedMin {
                rejected_capacity_sats: capacity_sats,
                observed_min_sats,
                kind,
                last_rejection: peer_msg.clone(),
            },
            Pause::BlockedBelowPeerMin {
                pubkey,
                capacity_sats,
                observed_min_sats,
                kind,
                last_rejection: peer_msg,
            },
        ),
        OpenOutcome::CounterpartyRejected { peer_msg } => (
            PeerState::Rejected {
                rejected_capacity_sats: capacity_sats,
                last_rejection: peer_msg.clone(),
            },
            Pause::PeerRejected {
                pubkey,
                last_rejection: peer_msg,
            },
        ),
        OpenOutcome::HolderFundingFailed { reason }
        | OpenOutcome::OpenFailed { reason }
        | OpenOutcome::LocalRefusal { reason } => (
            PeerState::Failed {
                reason: reason.clone(),
            },
            Pause::OpenFailed {
                pubkey,
                failure: reason,
            },
        ),
        OpenOutcome::TimedOut { user_channel_id } => (
            PeerState::TimedOut {
                user_channel_id: user_channel_id.clone(),
            },
            Pause::OpenTimedOut {
                pubkey,
                user_channel_id,
            },
        ),
        OpenOutcome::Unknown { detail, .. } => {
            return Ok(Some(Pause::OpenOutcomeUnknown {
                pubkey,
                detail: Some(printable(&detail)),
            }));
        }
        OpenOutcome::InsufficientFunds { .. } => {
            // Above what is spendable, so the next tick waits instead of asking again.
            let floor = needed_sats.max(spendable_sats.saturating_add(run.fee_buffer_sats));
            next.set_peer(&peer.pubkey, PeerState::Unopened);
            next.funding_floor = Some(FundingFloor {
                min_spendable_sats: floor,
                unopened: set,
            });
            commit(state, next, fx)?;
            return awaiting_funds(manifest, node, &short(floor), state, fx).map(Some);
        }
        OpenOutcome::PeerDisconnected { reason } => {
            next.set_peer(&peer.pubkey, PeerState::Unopened);
            commit(state, next, fx)?;
            return connection_failed(run, peer, reason).map(Some);
        }
    };
    next.set_peer(&peer.pubkey, peer_state);
    commit(state, next, fx)?;
    Ok(Some(pause))
}

/// `Done` up to the paused stage, `Pending` after it, `Skipped` where the profile has no such stage.
fn stages(profile: ProfileKind, paused: Option<Stage>) -> [(Stage, StageStatus); 5] {
    let skipped = |stage| match profile {
        ProfileKind::WalletBackend => stage != Stage::Sync,
        ProfileKind::PrivateNode | ProfileKind::RoutingNode => stage == Stage::Verify,
        ProfileKind::FullLsp => false,
    };
    let mut reached = false;
    [
        Stage::Sync,
        Stage::Seed,
        Stage::Channels,
        Stage::Fund,
        Stage::Verify,
    ]
    .map(|stage| {
        let status = if skipped(stage) {
            StageStatus::Skipped
        } else if paused == Some(stage) {
            reached = true;
            StageStatus::Paused
        } else if reached || (stage == Stage::Channels && paused == Some(Stage::Fund)) {
            // Waiting for funds leaves channels unopened.
            StageStatus::Pending
        } else {
            StageStatus::Done
        };
        (stage, status)
    })
}

/// One pass over the stages, opening at most one channel.
pub fn tick<E: Effects>(
    manifest: &Manifest,
    run: &mut Run,
    state: &mut State,
    fx: &mut E,
) -> Result<Report, RunError> {
    let report = |state: &State, pause: Option<Pause>, node_id, balances| Report {
        stages: stages(manifest.profile, pause.as_ref().map(Pause::stage)),
        pause,
        node_id,
        balances,
        peers: manifest
            .peers()
            .iter()
            .map(|p| (p.clone(), state.peer(&p.pubkey).clone()))
            .collect(),
    };
    let node_id = match sync(manifest, fx)? {
        Ok(synced) => synced.node_id,
        Err(pause) => return Ok(report(state, Some(pause), None, None)),
    };
    let Some(node) = &manifest.node else {
        return Ok(report(state, None, None, None));
    };
    if state.seed_confirmed_at.is_none() {
        return Ok(report(
            state,
            Some(Pause::SeedBackupRequired),
            node_id,
            None,
        ));
    }
    let balances = fx.balances()?;
    let channels = fx.channels()?;
    let mut next = state.clone();
    let held = channels_stage(&node.peers, &channels, &mut next);
    commit(state, next, fx)?;
    let pause = match held {
        Some(pause) => Some(pause),
        None => fund_and_open(
            manifest,
            node,
            &channels,
            balances.spendable_onchain_balance_sats,
            run,
            state,
            fx,
        )?,
    };
    Ok(report(state, pause, node_id, Some(balances)))
}

#[cfg(test)]
mod tests;
