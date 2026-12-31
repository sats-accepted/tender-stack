use std::collections::VecDeque;

use tender_stack_core::types::Network;

use super::*;
use crate::manifest::Lsps2;

const A: &str = "02aa";
const B: &str = "02bb";
const RESERVE: u64 = 25_000;
const BUFFER: u64 = 2_000;
const CAPACITY: u64 = 100_000;
/// Both peers unopened: each its capacity, the fee buffer and the anchor reserve.
const BOTH: u64 = 2 * (CAPACITY + BUFFER + RESERVE);

fn peer(pubkey: &str) -> Peer {
    Peer {
        pubkey: pubkey.into(),
        address: "127.0.0.1:9735".into(),
        capacity_sats: CAPACITY,
        announce: false,
    }
}

fn manifest(profile: ProfileKind, peers: Vec<Peer>) -> Manifest {
    let node = (profile != ProfileKind::WalletBackend).then(|| Node {
        cli: "cli".into(),
        export_seed: "export-seed".into(),
        lsps2: (profile == ProfileKind::FullLsp).then_some(Lsps2 {
            advertise_service: false,
            opening_fee_ppm: 10_000,
            min_opening_fee_msat: 0,
            min_payment_size_msat: 1_010_102,
            max_payment_size_msat: 250_000_000,
            over_provisioning_ppm: 1_000_000,
        }),
        peers,
    });
    Manifest {
        anchor_reserve_per_channel_sats: RESERVE,
        profile,
        network: Network::Regtest,
        state_dir: "state".into(),
        tender_stack: "tender-stack".into(),
        bitcoin_cli: "bitcoin-cli".into(),
        node,
    }
}

fn two_peers() -> Manifest {
    manifest(ProfileKind::FullLsp, vec![peer(A), peer(B)])
}

struct Fake {
    status: ServiceStatus,
    chain: Result<ChainInfo, RunError>,
    node: Result<NodeInfo, RunError>,
    channels: Vec<Channel>,
    spendable: u64,
    addresses: u32,
    connects: VecDeque<ConnectOutcome>,
    opens: VecDeque<OpenOutcome>,
    calls: Vec<String>,
    saved: State,
}

impl Fake {
    fn new() -> Self {
        Self {
            status: ServiceStatus {
                healthy: true,
                units: vec![("ldk-server-regtest.service".into(), true)],
            },
            chain: Ok(ChainInfo {
                blocks: 100,
                headers: 100,
                initial_block_download: false,
            }),
            node: Ok(NodeInfo {
                node_id: "03ff".into(),
                best_block_height: 100,
            }),
            channels: vec![],
            spendable: 10 * BOTH,
            addresses: 0,
            connects: VecDeque::new(),
            opens: VecDeque::new(),
            calls: vec![],
            saved: State::default(),
        }
    }

    fn calls_of(&self, verb: &str) -> usize {
        self.calls.iter().filter(|c| c.starts_with(verb)).count()
    }
}

impl Effects for Fake {
    fn service_status(&mut self) -> Result<ServiceStatus, RunError> {
        Ok(self.status.clone())
    }

    fn chain_info(&mut self) -> Result<ChainInfo, RunError> {
        self.chain.clone()
    }

    fn node_info(&mut self) -> Result<NodeInfo, RunError> {
        self.node.clone()
    }

    fn channels(&mut self) -> Result<Vec<Channel>, RunError> {
        Ok(self.channels.clone())
    }

    fn balances(&mut self) -> Result<Balances, RunError> {
        Ok(Balances {
            total_onchain_balance_sats: self.spendable,
            spendable_onchain_balance_sats: self.spendable,
            total_anchor_channels_reserve_sats: 0,
            total_lightning_balance_sats: 0,
        })
    }

    fn new_address(&mut self) -> Result<String, RunError> {
        self.addresses += 1;
        Ok(format!("address{}", self.addresses))
    }

    fn connect(&mut self, peer: &Peer) -> ConnectOutcome {
        self.calls.push(format!("connect {}", peer.pubkey));
        self.connects
            .pop_front()
            .unwrap_or(ConnectOutcome::Connected)
    }

    fn open(&mut self, peer: &Peer) -> OpenOutcome {
        self.calls.push(format!(
            "open {} while {}",
            peer.pubkey,
            self.saved.peer(&peer.pubkey).name()
        ));
        self.opens.pop_front().expect("no open was expected")
    }

    fn now(&mut self) -> String {
        "1".into()
    }

    fn save(&mut self, state: &State) -> Result<(), RunError> {
        self.saved = state.clone();
        Ok(())
    }
}

/// A run past the seed gate, over a manifest and a fake host.
struct Bench {
    manifest: Manifest,
    run: Run,
    state: State,
    fake: Fake,
}

impl Bench {
    fn new(manifest: Manifest) -> Self {
        let mut state = State::default();
        state.seed_confirmed_at = Some("0".into());
        Self {
            manifest,
            run: Run::new(false, BUFFER),
            state,
            fake: Fake::new(),
        }
    }

    fn tick(&mut self) -> Result<Report, RunError> {
        let report = tick(
            &self.manifest,
            &mut self.run,
            &mut self.state,
            &mut self.fake,
        );
        if self.fake.saved != State::default() {
            assert_eq!(self.state, self.fake.saved, "a change was not saved");
        }
        report
    }

    fn pause(&mut self) -> Option<Pause> {
        self.tick().expect("a report").pause
    }

    fn start(&mut self, startup: &Startup) -> Result<(), RunError> {
        start(&self.manifest, startup, &mut self.state, &mut self.fake)
    }
}

fn channel(pubkey: &str) -> Channel {
    Channel {
        counterparty: pubkey.into(),
        user_channel_id: format!("id-{pubkey}"),
        funding_txo: Some(format!("{pubkey}:0")),
        confirmations: 6,
        is_outbound: true,
        is_channel_ready: true,
        is_usable: true,
        is_announced: false,
        closing: false,
    }
}

fn unconfirmed(pubkey: &str) -> Channel {
    Channel {
        confirmations: 0,
        is_channel_ready: false,
        is_usable: false,
        ..channel(pubkey)
    }
}

fn opened(pubkey: &str) -> PeerState {
    PeerState::Opened {
        user_channel_id: format!("id-{pubkey}"),
        funding_txo: format!("{pubkey}:0"),
    }
}

fn broadcast(pubkey: &str) -> OpenOutcome {
    OpenOutcome::BroadcastPending {
        user_channel_id: format!("id-{pubkey}"),
        funding_txo: format!("{pubkey}:0"),
    }
}

fn pubkey() -> String {
    A.into()
}

/// The tick that sees `outcome`, the tick after it, the state left and the opens made.
fn open_then_tick_again(outcome: OpenOutcome) -> (Pause, Option<Pause>, PeerState, usize) {
    let mut bench = Bench::new(manifest(ProfileKind::FullLsp, vec![peer(A)]));
    bench.fake.opens = [outcome, broadcast(A)].into();
    let first = bench.pause().expect("a pause");
    let state = bench.state.peer(A).clone();
    let second = bench.pause();
    assert_eq!(
        bench.fake.calls[..2],
        ["connect 02aa", "open 02aa while attempting"]
    );
    (first, second, state, bench.fake.calls_of("open"))
}

#[test]
fn a_broadcast_is_opened_and_waited_for() {
    let mut bench = Bench::new(two_peers());
    bench.fake.opens = [broadcast(A), broadcast(B)].into();
    let waiting = Some(Pause::AwaitingConfirmations { pubkey: pubkey() });
    assert_eq!(bench.pause(), waiting);
    assert_eq!(*bench.state.peer(A), opened(A));
    bench.fake.channels = vec![unconfirmed(A)];
    assert_eq!(bench.pause(), waiting);
    assert_eq!(bench.fake.calls_of("open"), 1);
    bench.fake.channels = vec![channel(A)];
    assert_eq!(
        bench.pause(),
        Some(Pause::AwaitingConfirmations { pubkey: B.into() })
    );
    bench.fake.channels = vec![channel(A), channel(B)];
    let report = bench.tick().expect("ready");
    assert_eq!(report.pause, None);
    assert_eq!(report.stages.map(|(_, s)| s), [StageStatus::Done; 5]);
    assert_eq!(bench.fake.calls_of("open"), 2);
}

#[test]
fn a_minimum_rejection_blocks_until_the_capacity_clears_it() {
    let (first, second, state, opens) =
        open_then_tick_again(OpenOutcome::CounterpartyMinRejected {
            observed_min_sats: 200_000,
            kind: MinKind::Funding,
            peer_msg: "small".into(),
        });
    let blocked = Pause::BlockedBelowPeerMin {
        pubkey: pubkey(),
        capacity_sats: CAPACITY,
        observed_min_sats: 200_000,
        kind: MinKind::Funding,
        last_rejection: "small".into(),
    };
    assert!(!blocked.polls());
    assert_eq!(first, blocked);
    assert_eq!(second, Some(blocked));
    assert_eq!(opens, 1);
    assert_eq!(
        state,
        PeerState::BlockedMin {
            rejected_capacity_sats: CAPACITY,
            observed_min_sats: 200_000,
            kind: MinKind::Funding,
            last_rejection: "small".into(),
        }
    );
}

#[test]
fn a_raised_capacity_unblocks_only_past_both_bounds() {
    for (capacity_sats, opens) in [(150_000, 0), (199_999, 0), (200_000, 1)] {
        let mut wanted = peer(A);
        wanted.capacity_sats = capacity_sats;
        let mut bench = Bench::new(manifest(ProfileKind::FullLsp, vec![wanted]));
        bench.state.set_peer(
            A,
            PeerState::BlockedMin {
                rejected_capacity_sats: CAPACITY,
                observed_min_sats: 200_000,
                kind: MinKind::Funding,
                last_rejection: "small".into(),
            },
        );
        bench.fake.opens = [broadcast(A)].into();
        bench.pause();
        assert_eq!(bench.fake.calls_of("open"), opens, "{capacity_sats}");
    }
}

#[test]
fn a_usable_capacity_minimum_blocks_the_capacity_that_was_refused() {
    let mut bench = Bench::new(manifest(ProfileKind::FullLsp, vec![peer(A)]));
    bench.state.set_peer(
        A,
        PeerState::BlockedMin {
            rejected_capacity_sats: CAPACITY,
            observed_min_sats: CAPACITY - 1,
            kind: MinKind::UsableCapacity,
            last_rejection: "small".into(),
        },
    );
    assert!(matches!(
        bench.pause(),
        Some(Pause::BlockedBelowPeerMin { .. })
    ));
}

#[test]
fn every_failure_is_recorded_and_not_retried() {
    let cases = [
        (
            OpenOutcome::CounterpartyRejected {
                peer_msg: "no".into(),
            },
            PeerState::Rejected {
                rejected_capacity_sats: CAPACITY,
                last_rejection: "no".into(),
            },
            Pause::PeerRejected {
                pubkey: pubkey(),
                last_rejection: "no".into(),
            },
        ),
        (
            OpenOutcome::HolderFundingFailed {
                reason: "holder".into(),
            },
            PeerState::Failed {
                reason: "holder".into(),
            },
            Pause::OpenFailed {
                pubkey: pubkey(),
                failure: "holder".into(),
            },
        ),
        (
            OpenOutcome::OpenFailed {
                reason: "gone".into(),
            },
            PeerState::Failed {
                reason: "gone".into(),
            },
            Pause::OpenFailed {
                pubkey: pubkey(),
                failure: "gone".into(),
            },
        ),
        (
            OpenOutcome::LocalRefusal {
                reason: "local".into(),
            },
            PeerState::Failed {
                reason: "local".into(),
            },
            Pause::OpenFailed {
                pubkey: pubkey(),
                failure: "local".into(),
            },
        ),
        (
            OpenOutcome::TimedOut {
                user_channel_id: Some("7".into()),
            },
            PeerState::TimedOut {
                user_channel_id: Some("7".into()),
            },
            Pause::OpenTimedOut {
                pubkey: pubkey(),
                user_channel_id: Some("7".into()),
            },
        ),
    ];
    for (outcome, state, pause) in cases {
        let (first, second, left, opens) = open_then_tick_again(outcome);
        assert!(!pause.polls());
        assert_eq!(first, pause);
        assert_eq!(second, Some(pause));
        assert_eq!(left, state);
        assert_eq!(opens, 1);
    }
}

#[test]
fn an_unknown_outcome_stays_an_attempt() {
    let (first, second, state, opens) = open_then_tick_again(OpenOutcome::Unknown {
        exit_code: Some(1),
        detail: "transport".into(),
    });
    assert_eq!(
        first,
        Pause::OpenOutcomeUnknown {
            pubkey: pubkey(),
            detail: Some("transport".into()),
        }
    );
    assert_eq!(
        second,
        Some(Pause::OpenOutcomeUnknown {
            pubkey: pubkey(),
            detail: None,
        })
    );
    assert_eq!(
        state,
        PeerState::Attempting {
            started_at: "1".into()
        }
    );
    assert_eq!(opens, 1);
}

#[test]
fn a_funded_channel_resolves_an_unresolved_attempt() {
    for state in [
        PeerState::Attempting {
            started_at: "1".into(),
        },
        PeerState::TimedOut {
            user_channel_id: None,
        },
    ] {
        let mut bench = Bench::new(manifest(ProfileKind::FullLsp, vec![peer(A)]));
        bench.state.set_peer(A, state);
        let mut unfunded = unconfirmed(A);
        unfunded.funding_txo = None;
        bench.fake.channels = vec![unfunded];
        assert_eq!(
            bench.pause(),
            Some(Pause::AwaitingConfirmations { pubkey: pubkey() })
        );
        assert_ne!(*bench.state.peer(A), opened(A), "unfunded is not adopted");
        bench.fake.channels = vec![channel(A)];
        assert_eq!(bench.pause(), None);
        assert_eq!(*bench.state.peer(A), opened(A));
    }
}

#[test]
fn insufficient_funds_raise_the_floor_and_wait() {
    let mut bench = Bench::new(two_peers());
    bench.fake.spendable = BOTH;
    bench.fake.opens = [
        OpenOutcome::InsufficientFunds {
            reason: "short".into(),
        },
        broadcast(A),
    ]
    .into();
    let waiting = Some(Pause::AwaitingFunds {
        deposit_address: "address1".into(),
        spendable_sats: BOTH,
        needed_sats: BOTH + BUFFER,
        shortfall_sats: BUFFER,
        additional_anchor_reserve_sats: 2 * RESERVE,
        lsps2_ceiling_sats: Some(500_000),
    });
    assert_eq!(bench.pause(), waiting);
    assert_eq!(*bench.state.peer(A), PeerState::Unopened);
    assert_eq!(bench.pause(), waiting);
    assert_eq!(bench.fake.calls_of("open"), 1);
    bench.fake.spendable = BOTH + BUFFER;
    assert_eq!(
        bench.pause(),
        Some(Pause::AwaitingConfirmations { pubkey: pubkey() })
    );
    assert_eq!(bench.state.funding_floor, None);
    assert_eq!(bench.state.deposit_address, None);
}

#[test]
fn a_floor_is_dropped_when_the_unopened_set_changes() {
    let mut bench = Bench::new(two_peers());
    bench.state.funding_floor = Some(FundingFloor {
        min_spendable_sats: 100 * BOTH,
        unopened: [(B.to_owned(), CAPACITY), (A.to_owned(), CAPACITY)].into(),
    });
    bench.fake.spendable = BOTH;
    assert!(matches!(bench.pause(), Some(Pause::AwaitingFunds { .. })));
    bench.manifest = manifest(ProfileKind::FullLsp, vec![peer(B), peer(A)]);
    assert!(matches!(bench.pause(), Some(Pause::AwaitingFunds { .. })));
    bench.manifest = manifest(ProfileKind::FullLsp, vec![peer(A)]);
    bench.fake.opens = [broadcast(A)].into();
    bench.pause();
    assert_eq!(bench.fake.calls_of("open"), 1);
}

#[test]
fn the_deposit_address_is_saved_and_reused() {
    let mut bench = Bench::new(two_peers());
    bench.fake.spendable = BOTH - 1;
    let report = bench.tick().expect("a report");
    assert_eq!(
        bench.fake.saved.deposit_address.as_deref(),
        Some("address1")
    );
    assert_eq!(
        report.stages.map(|(_, s)| s),
        [
            StageStatus::Done,
            StageStatus::Done,
            StageStatus::Pending,
            StageStatus::Paused,
            StageStatus::Pending,
        ]
    );
    bench.tick().expect("a report");
    assert_eq!(bench.fake.addresses, 1);
    assert_eq!(bench.fake.calls, Vec::<String>::new());
}

fn refused_connection() -> ConnectOutcome {
    ConnectOutcome::Failed {
        reason: "refused".into(),
    }
}

#[test]
fn an_offline_peer_is_never_attempted() {
    let mut bench = Bench::new(two_peers());
    bench.fake.connects = [refused_connection()].into();
    assert_eq!(
        bench.tick(),
        Err(RunError::PeerUnreachable {
            pubkey: pubkey(),
            attempts: 1,
            reason: "refused".into(),
        })
    );
    assert_eq!(*bench.state.peer(A), PeerState::Unopened);
    assert_eq!(bench.fake.calls_of("open"), 0);
}

#[test]
fn watch_retries_a_connection_three_times() {
    let mut bench = Bench::new(two_peers());
    bench.run = Run::new(true, BUFFER);
    bench.fake.connects = std::iter::repeat_n(refused_connection(), 4).collect();
    for attempts in 1..=3 {
        let pause = bench.pause().expect("a pause");
        assert!(pause.polls());
        assert_eq!(
            pause,
            Pause::PeerConnectFailed {
                pubkey: pubkey(),
                failure: "refused".into(),
                attempts,
            }
        );
    }
    assert!(matches!(
        bench.tick(),
        Err(RunError::PeerUnreachable { attempts: 4, .. })
    ));
}

#[test]
fn one_peers_failed_connections_do_not_count_against_another() {
    let mut bench = Bench::new(two_peers());
    bench.run = Run::new(true, BUFFER);
    bench.fake.connects = std::iter::repeat_n(refused_connection(), 3).collect();
    bench.pause();
    bench.pause();
    bench.fake.channels = vec![channel(A)];
    assert_eq!(
        bench.pause(),
        Some(Pause::PeerConnectFailed {
            pubkey: B.into(),
            failure: "refused".into(),
            attempts: 1,
        })
    );
}

#[test]
fn a_disconnect_during_the_open_is_retried_and_bounded() {
    let dropped = OpenOutcome::PeerDisconnected {
        reason: "closed".into(),
    };
    let mut once = Bench::new(two_peers());
    once.fake.opens = [dropped.clone()].into();
    assert!(matches!(
        once.tick(),
        Err(RunError::PeerUnreachable { attempts: 1, .. })
    ));
    assert_eq!(*once.state.peer(A), PeerState::Unopened);

    let mut watch = Bench::new(two_peers());
    watch.run = Run::new(true, BUFFER);
    watch.fake.opens = std::iter::repeat_n(dropped, 4).collect();
    for _ in 0..3 {
        assert!(matches!(
            watch.pause(),
            Some(Pause::PeerConnectFailed { .. })
        ));
        assert_eq!(*watch.state.peer(A), PeerState::Unopened);
    }
    // Connecting each time does not start the count over.
    assert!(watch.tick().is_err());
    assert_eq!(watch.fake.calls_of("open"), 4);
}

#[test]
fn the_channel_pauses_keep_their_order() {
    let announced = |pubkey| Peer {
        announce: true,
        ..peer(pubkey)
    };
    let mut bench = Bench::new(manifest(
        ProfileKind::FullLsp,
        vec![announced(A), announced(B)],
    ));
    bench
        .state
        .set_peer(A, PeerState::Failed { reason: "x".into() });
    let announced_channel = Channel {
        is_announced: true,
        ..channel(B)
    };
    let mut expect = |channels: Vec<Channel>, pause: Pause| {
        bench.fake.channels = channels;
        assert_eq!(bench.pause(), Some(pause));
    };
    let b = || B.to_owned();
    expect(
        vec![channel(B)],
        Pause::ChannelUnannouncedMismatch { pubkey: b() },
    );
    let shallow = Channel {
        confirmations: 5,
        is_usable: false,
        ..announced_channel.clone()
    };
    expect(
        vec![shallow],
        Pause::AwaitingAnnouncementConfirmations { pubkey: b() },
    );
    let offline = Channel {
        is_usable: false,
        ..announced_channel.clone()
    };
    expect(vec![offline.clone()], Pause::PeerOffline { pubkey: b() });
    // A peer's channel to us says nothing about ours to it.
    let inbound = Channel {
        is_outbound: false,
        ..unconfirmed(B)
    };
    expect(
        vec![announced_channel.clone(), inbound],
        Pause::OpenFailed {
            pubkey: pubkey(),
            failure: "x".into(),
        },
    );
    // One ready channel is enough, unless one of them is closing.
    expect(
        vec![offline.clone(), announced_channel.clone()],
        Pause::OpenFailed {
            pubkey: pubkey(),
            failure: "x".into(),
        },
    );
    let closing = Channel {
        closing: true,
        ..announced_channel.clone()
    };
    expect(
        vec![unconfirmed(A), announced_channel, closing],
        Pause::PeerClosing { pubkey: b() },
    );
}

#[test]
fn a_closed_channel_is_not_reopened_by_itself() {
    let mut bench = Bench::new(manifest(ProfileKind::FullLsp, vec![peer(A)]));
    bench.state.set_peer(A, opened(A));
    assert_eq!(
        bench.pause(),
        Some(Pause::PeerPreviouslyClosed { pubkey: pubkey() })
    );
    assert_eq!(bench.fake.calls, Vec::<String>::new());
}

#[test]
fn an_unconfirmed_open_to_a_removed_peer_holds_the_next() {
    let mut bench = Bench::new(manifest(ProfileKind::FullLsp, vec![peer(B)]));
    bench.state.set_peer(A, opened(A));
    bench.fake.channels = vec![unconfirmed(A)];
    assert_eq!(
        bench.pause(),
        Some(Pause::AwaitingConfirmations { pubkey: pubkey() })
    );
    assert_eq!(bench.fake.calls_of("open"), 0);
    bench.fake.channels = vec![channel(A)];
    bench.fake.opens = [broadcast(B)].into();
    bench.pause();
    assert_eq!(bench.fake.calls_of("open"), 1);
}

#[test]
fn sync_is_checked_first() {
    let mut bench = Bench::new(two_peers());
    bench.state = State::default();
    bench.fake.status = ServiceStatus {
        healthy: false,
        units: vec![
            ("ldk-server-regtest.service".into(), true),
            ("bitcoind-regtest.service".into(), false),
        ],
    };
    assert_eq!(
        bench.pause(),
        Some(Pause::ServicesUnhealthy {
            units: vec!["bitcoind-regtest.service".into()]
        })
    );
    bench.fake.status = ServiceStatus {
        healthy: true,
        units: vec![],
    };
    assert_eq!(
        bench.pause(),
        Some(Pause::ServicesUnhealthy {
            units: vec!["ldk-server-regtest.service".into()]
        })
    );
    bench.fake.status = Fake::new().status;
    let behind = ChainInfo {
        blocks: 99,
        headers: 100,
        initial_block_download: false,
    };
    bench.fake.chain = Ok(behind);
    assert_eq!(
        bench.pause(),
        Some(Pause::BitcoindSyncing {
            chain: Some(behind),
            detail: None,
        })
    );
    bench.fake.chain = Fake::new().chain;
    bench.fake.node = Ok(NodeInfo {
        node_id: "03ff".into(),
        best_block_height: 98,
    });
    let pause = bench.pause().expect("a pause");
    assert!(pause.polls());
    assert_eq!(pause.reason(), "ldk_server_syncing");
    bench.fake.node = Ok(NodeInfo {
        node_id: "03ff".into(),
        best_block_height: 99,
    });
    assert_eq!(bench.pause(), Some(Pause::SeedBackupRequired));
}

#[test]
fn a_wallet_backend_only_syncs() {
    let mut bench = Bench::new(manifest(ProfileKind::WalletBackend, vec![]));
    bench.state = State::default();
    bench.fake.status.units.clear();
    let report = bench.tick().expect("ready");
    assert_eq!(report.pause, None);
    let mut expected = [StageStatus::Skipped; 5];
    expected[0] = StageStatus::Done;
    assert_eq!(report.stages.map(|(_, s)| s), expected);
}

fn retry(pubkey: &str) -> Startup {
    Startup {
        retry: vec![pubkey.into()],
        ..Startup::default()
    }
}

fn reopen(pubkey: &str) -> Startup {
    Startup {
        reopen: vec![pubkey.into()],
        ..Startup::default()
    }
}

fn code(result: Result<(), RunError>) -> &'static str {
    match result {
        Err(RunError::Usage { code, .. }) => code,
        other => panic!("{other:?}"),
    }
}

#[test]
fn the_seed_confirmation_keeps_its_first_time() {
    let mut bench = Bench::new(two_peers());
    bench.state = State::default();
    let confirm = Startup {
        confirm_seed_backup: true,
        ..Startup::default()
    };
    bench.start(&confirm).expect("confirmed");
    assert_eq!(bench.fake.saved.seed_confirmed_at.as_deref(), Some("1"));
    bench.state.seed_confirmed_at = Some("0".into());
    bench.start(&confirm).expect("confirmed");
    assert_eq!(bench.state.seed_confirmed_at.as_deref(), Some("0"));
}

#[test]
fn retry_takes_a_declared_peer_that_has_something_to_retry() {
    let mut bench = Bench::new(two_peers());
    assert_eq!(code(bench.start(&retry("02cc"))), "unknown_peer");
    assert_eq!(code(bench.start(&retry(A))), "wrong_peer_state");
    bench.state.set_peer(A, opened(A));
    assert_eq!(code(bench.start(&retry(A))), "wrong_peer_state");
    for state in [
        PeerState::Attempting {
            started_at: "1".into(),
        },
        PeerState::BlockedMin {
            rejected_capacity_sats: CAPACITY,
            observed_min_sats: 2 * CAPACITY,
            kind: MinKind::Funding,
            last_rejection: String::new(),
        },
        PeerState::Rejected {
            rejected_capacity_sats: 1,
            last_rejection: String::new(),
        },
        PeerState::Failed {
            reason: String::new(),
        },
        PeerState::TimedOut {
            user_channel_id: None,
        },
    ] {
        bench.state.set_peer(A, state);
        bench.start(&retry(A)).expect("retried");
        assert_eq!(*bench.state.peer(A), PeerState::Unopened);
    }
}

#[test]
fn flags_apply_all_or_none() {
    let mut bench = Bench::new(two_peers());
    bench
        .state
        .set_peer(A, PeerState::Failed { reason: "x".into() });
    let startup = Startup {
        retry: vec![A.into(), B.into()],
        ..Startup::default()
    };
    assert_eq!(code(bench.start(&startup)), "wrong_peer_state");
    assert_eq!(
        *bench.state.peer(A),
        PeerState::Failed { reason: "x".into() }
    );
}

#[test]
fn reopen_takes_a_closed_channel_alone() {
    let mut bench = Bench::new(two_peers());
    assert_eq!(code(bench.start(&reopen("02cc"))), "unknown_peer");
    assert_eq!(code(bench.start(&reopen(A))), "wrong_peer_state");
    bench.state.set_peer(A, opened(A));
    let closing = Channel {
        closing: true,
        ..channel(A)
    };
    for live in [channel(A), closing, unconfirmed(A)] {
        bench.fake.channels = vec![live];
        assert_eq!(code(bench.start(&reopen(A))), "channel_exists");
        assert_eq!(*bench.state.peer(A), opened(A));
    }
    bench.fake.channels.clear();
    bench.start(&reopen(A)).expect("reopened");
    assert_eq!(*bench.state.peer(A), PeerState::Unopened);
}
