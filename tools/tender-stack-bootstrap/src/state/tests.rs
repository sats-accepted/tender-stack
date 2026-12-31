use std::os::unix::fs::symlink;

use super::*;

struct Scratch(PathBuf);

impl Scratch {
    fn new(name: &str) -> Self {
        let dir =
            std::env::temp_dir().join(format!("tender-stack-state-{name}-{}", std::process::id()));
        fs::create_dir(&dir).expect("a new directory");
        Self(dir)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn full() -> State {
    let mut state = State {
        seed_confirmed_at: Some("1".into()),
        deposit_address: Some("bcrt1q".into()),
        funding_floor: Some(FundingFloor {
            min_spendable_sats: 9,
            unopened: [("02bb".to_owned(), 2), ("02aa".to_owned(), 1)].into(),
        }),
        peers: BTreeMap::new(),
    };
    for (pubkey, peer) in [
        (
            "a",
            PeerState::Attempting {
                started_at: "2".into(),
            },
        ),
        (
            "b",
            PeerState::BlockedMin {
                rejected_capacity_sats: 1,
                observed_min_sats: 2,
                kind: MinKind::UsableCapacity,
                last_rejection: "\"no\"".into(),
            },
        ),
        (
            "c",
            PeerState::Rejected {
                rejected_capacity_sats: 3,
                last_rejection: "no".into(),
            },
        ),
        (
            "d",
            PeerState::Failed {
                reason: "why".into(),
            },
        ),
        (
            "e",
            PeerState::TimedOut {
                user_channel_id: None,
            },
        ),
        (
            "f",
            PeerState::TimedOut {
                user_channel_id: Some("7".into()),
            },
        ),
        (
            "g",
            PeerState::Opened {
                user_channel_id: "8".into(),
                funding_txo: "ab:0".into(),
            },
        ),
    ] {
        state.set_peer(pubkey, peer);
    }
    state
}

#[test]
fn every_state_survives_the_file() {
    let scratch = Scratch::new("roundtrip");
    let store = Store::open(&scratch.0.join("net")).expect("open");
    assert_eq!(store.load(), Ok(State::default()));
    store.save(&full()).expect("save");
    assert_eq!(store.load(), Ok(full()));
    let mode = |name: &str| {
        let path = scratch.0.join(name);
        fs::metadata(path).expect("metadata").permissions().mode() & 0o777
    };
    assert_eq!(mode("net"), 0o700);
    assert_eq!(mode("net/state.json"), 0o600);
}

#[test]
fn a_second_run_finds_the_lock_busy() {
    let scratch = Scratch::new("lock");
    let first = Store::open(&scratch.0).expect("open");
    assert_eq!(
        Store::open(&scratch.0).map(|_| ()),
        Err(RunError::LockBusy {
            path: scratch.0.join("lock")
        })
    );
    drop(first);
    assert!(Store::open(&scratch.0).is_ok());
}

#[test]
fn a_corrupt_or_newer_state_is_kept() {
    let scratch = Scratch::new("corrupt");
    let store = Store::open(&scratch.0).expect("open");
    let newer = full()
        .to_json()
        .to_string()
        .replace("\"version\":1", "\"version\":2");
    for text in [
        &b""[..],
        b"{",
        b"{}",
        newer.as_bytes(),
        b"{\"version\":1\xff}",
    ] {
        fs::write(scratch.0.join("state.json"), text).expect("write");
        assert!(
            matches!(store.load(), Err(RunError::CorruptState { .. })),
            "{text:?}"
        );
        assert_eq!(
            fs::read(scratch.0.join("state.json")).ok().as_deref(),
            Some(text)
        );
    }
}

#[test]
fn a_symlinked_state_is_refused() {
    let scratch = Scratch::new("symlink");
    let store = Store::open(&scratch.0).expect("open");
    let target = scratch.0.join("elsewhere");
    fs::write(&target, "untouched").expect("write");
    symlink(&target, scratch.0.join("state.json")).expect("symlink");
    let refused = |r: Result<(), RunError>| {
        assert!(
            matches!(&r, Err(RunError::StateIo { cause, .. }) if cause == "it is a symlink"),
            "{r:?}"
        );
    };
    refused(store.load().map(|_| ()));
    refused(store.save(&full()));
    assert_eq!(
        fs::read_to_string(&target).ok().as_deref(),
        Some("untouched")
    );
}

fn assert_symlink_refused<T: std::fmt::Debug>(result: Result<T, RunError>, path: &Path) {
    assert!(
        matches!(&result, Err(RunError::StateIo { path: at, cause, .. })
            if at == path && cause == "it is a symlink"),
        "{result:?}"
    );
}

#[test]
fn a_symlinked_directory_is_refused_and_left_alone() {
    let scratch = Scratch::new("symlink-dir");
    let target = scratch.0.join("target");
    fs::create_dir(&target).expect("target");
    fs::set_permissions(&target, fs::Permissions::from_mode(0o755)).expect("mode");
    let link = scratch.0.join("link");
    symlink(&target, &link).expect("symlink");
    assert_symlink_refused(Store::open(&link), &link);
    assert_symlink_refused(Store::open(&scratch.0.join("link/")), &link);
    let mode = fs::metadata(&target)
        .expect("metadata")
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o755);
    assert!(!target.join("lock").exists());
}

#[test]
fn a_symlinked_lock_is_refused() {
    let scratch = Scratch::new("symlink-lock");
    let target = scratch.0.join("elsewhere");
    let lock = scratch.0.join("lock");
    symlink(&target, &lock).expect("symlink");
    assert_symlink_refused(Store::open(&scratch.0), &lock);
    assert!(!target.exists(), "the link was followed");
}

#[test]
fn a_symlinked_temporary_is_refused_and_kept() {
    let scratch = Scratch::new("symlink-tmp");
    let store = Store::open(&scratch.0).expect("open");
    let target = scratch.0.join("elsewhere");
    fs::write(&target, "untouched").expect("write");
    let tmp = scratch.0.join("state.json.tmp");
    symlink(&target, &tmp).expect("symlink");
    assert_symlink_refused(store.save(&full()), &tmp);
    assert!(fs::symlink_metadata(&tmp).expect("kept").is_symlink());
    assert_eq!(
        fs::read_to_string(&target).ok().as_deref(),
        Some("untouched")
    );
}

#[test]
fn a_failed_replacement_leaves_no_temporary() {
    let scratch = Scratch::new("replace");
    let store = Store::open(&scratch.0).expect("open");
    fs::create_dir(scratch.0.join("state.json")).expect("in the way");
    assert!(matches!(
        store.save(&full()),
        Err(RunError::StateIo {
            operation: "replace",
            ..
        })
    ));
    assert!(!scratch.0.join("state.json.tmp").exists());
}
