//! Spec: specs/deployment-and-bootstrap.md: the progress that outlives a run, and the lock that keeps runs apart.

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, DirBuilder, File, OpenOptions, TryLockError};
use std::io::{ErrorKind, Read as _, Write as _};
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};

use tender_stack_core::json::{Json, JsonValue};

use crate::error::RunError;
use crate::rejection::MinKind;

/// Where one declared peer's open stands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PeerState {
    Unopened,
    Attempting {
        started_at: String,
    },
    BlockedMin {
        rejected_capacity_sats: u64,
        observed_min_sats: u64,
        kind: MinKind,
        last_rejection: String,
    },
    Rejected {
        rejected_capacity_sats: u64,
        last_rejection: String,
    },
    Failed {
        reason: String,
    },
    TimedOut {
        user_channel_id: Option<String>,
    },
    Opened {
        user_channel_id: String,
        funding_txo: String,
    },
}

impl PeerState {
    pub fn name(&self) -> &'static str {
        match self {
            Self::Unopened => "unopened",
            Self::Attempting { .. } => "attempting",
            Self::BlockedMin { .. } => "blocked_min",
            Self::Rejected { .. } => "rejected",
            Self::Failed { .. } => "failed",
            Self::TimedOut { .. } => "timed_out",
            Self::Opened { .. } => "opened",
        }
    }

    pub fn fields(&self) -> Vec<(&'static str, Json)> {
        let text = |s: &String| Json::String(s.clone());
        match self {
            Self::Unopened => vec![],
            Self::Attempting { started_at } => vec![("started_at", text(started_at))],
            Self::BlockedMin {
                rejected_capacity_sats,
                observed_min_sats,
                kind,
                last_rejection,
            } => vec![
                ("rejected_capacity_sats", Json::Int(*rejected_capacity_sats)),
                ("observed_min_sats", Json::Int(*observed_min_sats)),
                ("kind", Json::String(kind.as_str().into())),
                ("last_rejection", text(last_rejection)),
            ],
            Self::Rejected {
                rejected_capacity_sats,
                last_rejection,
            } => vec![
                ("rejected_capacity_sats", Json::Int(*rejected_capacity_sats)),
                ("last_rejection", text(last_rejection)),
            ],
            Self::Failed { reason } => vec![("reason", text(reason))],
            Self::TimedOut { user_channel_id } => vec![(
                "user_channel_id",
                user_channel_id.as_ref().map_or(Json::Null, text),
            )],
            Self::Opened {
                user_channel_id,
                funding_txo,
            } => vec![
                ("user_channel_id", text(user_channel_id)),
                ("funding_txo", text(funding_txo)),
            ],
        }
    }

    fn from_json(value: &JsonValue) -> Option<Self> {
        let text = |key| value.get(key)?.as_str().map(str::to_owned);
        let number = |key| value.get(key)?.as_u64();
        Some(match value.get("state")?.as_str()? {
            "attempting" => Self::Attempting {
                started_at: text("started_at")?,
            },
            "blocked_min" => Self::BlockedMin {
                rejected_capacity_sats: number("rejected_capacity_sats")?,
                observed_min_sats: number("observed_min_sats")?,
                kind: MinKind::parse(&text("kind")?)?,
                last_rejection: text("last_rejection")?,
            },
            "rejected" => Self::Rejected {
                rejected_capacity_sats: number("rejected_capacity_sats")?,
                last_rejection: text("last_rejection")?,
            },
            "failed" => Self::Failed {
                reason: text("reason")?,
            },
            "timed_out" => Self::TimedOut {
                user_channel_id: match value.get("user_channel_id")? {
                    JsonValue::Null => None,
                    id => Some(id.as_str()?.to_owned()),
                },
            },
            "opened" => Self::Opened {
                user_channel_id: text("user_channel_id")?,
                funding_txo: text("funding_txo")?,
            },
            _ => return None,
        })
    }
}

/// The balance the unopened peers were last found to need, over what the sum says.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FundingFloor {
    pub min_spendable_sats: u64,
    /// `(pubkey, capacity_sats)` of the peers it was found for.
    pub unopened: BTreeSet<(String, u64)>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct State {
    /// When the operator confirmed the seed backup.
    pub seed_confirmed_at: Option<String>,
    pub deposit_address: Option<String>,
    pub funding_floor: Option<FundingFloor>,
    /// No entry is `Unopened`.
    peers: BTreeMap<String, PeerState>,
}

const VERSION: u64 = 1;

impl State {
    pub fn peer(&self, pubkey: &str) -> &PeerState {
        self.peers.get(pubkey).unwrap_or(&PeerState::Unopened)
    }

    pub fn set_peer(&mut self, pubkey: &str, state: PeerState) {
        if state == PeerState::Unopened {
            self.peers.remove(pubkey);
        } else {
            self.peers.insert(pubkey.to_owned(), state);
        }
    }

    /// The peers with progress, declared or not.
    pub fn known_peers(&self) -> impl Iterator<Item = &str> {
        self.peers.keys().map(String::as_str)
    }

    pub fn to_json(&self) -> Json {
        let text = |s: &Option<String>| s.clone().map_or(Json::Null, Json::String);
        let floor = self.funding_floor.as_ref().map_or(Json::Null, |floor| {
            let unopened = floor.unopened.iter().map(|(pubkey, capacity)| {
                Json::Object(vec![
                    ("pubkey", Json::String(pubkey.clone())),
                    ("capacity_sats", Json::Int(*capacity)),
                ])
            });
            Json::Object(vec![
                ("min_spendable_sats", Json::Int(floor.min_spendable_sats)),
                ("unopened", Json::Array(unopened.collect())),
            ])
        });
        let peers = self.peers.iter().map(|(pubkey, state)| {
            let mut members = vec![
                ("pubkey", Json::String(pubkey.clone())),
                ("state", Json::String(state.name().into())),
            ];
            members.extend(state.fields());
            Json::Object(members)
        });
        Json::Object(vec![
            ("version", Json::Int(VERSION)),
            (
                "seed_backed_up",
                Json::Bool(self.seed_confirmed_at.is_some()),
            ),
            ("seed_confirmed_at", text(&self.seed_confirmed_at)),
            ("deposit_address", text(&self.deposit_address)),
            ("funding_floor", floor),
            ("peers", Json::Array(peers.collect())),
        ])
    }

    pub fn parse(text: &str) -> Result<Self, String> {
        let root = JsonValue::parse(text).map_err(|e| e.to_string())?;
        let version = root.get("version").and_then(JsonValue::as_u64);
        if version != Some(VERSION) {
            return Err(format!("version is not {VERSION}"));
        }
        let nullable = |key: &str| match root.get(key) {
            Some(JsonValue::Null) => Ok(None),
            Some(JsonValue::Str(s)) => Ok(Some(s.clone())),
            _ => Err(format!("{key} is missing or of another type")),
        };
        let backed_up = root
            .get("seed_backed_up")
            .and_then(JsonValue::as_bool)
            .ok_or("seed_backed_up is missing")?;
        let seed_confirmed_at = nullable("seed_confirmed_at")?;
        if backed_up != seed_confirmed_at.is_some() {
            return Err("seed_backed_up and seed_confirmed_at disagree".into());
        }
        let funding_floor = match root
            .get("funding_floor")
            .ok_or("funding_floor is missing")?
        {
            JsonValue::Null => None,
            floor => Some(parse_floor(floor).ok_or("funding_floor is malformed")?),
        };
        let mut state = Self {
            seed_confirmed_at,
            deposit_address: nullable("deposit_address")?,
            funding_floor,
            peers: BTreeMap::new(),
        };
        let peers = root.get("peers").and_then(JsonValue::as_array);
        for entry in peers.ok_or("peers is missing")? {
            let pubkey = entry
                .get("pubkey")
                .and_then(JsonValue::as_str)
                .ok_or("a peer has no pubkey")?;
            let peer =
                PeerState::from_json(entry).ok_or_else(|| format!("peer {pubkey} is malformed"))?;
            if state.peers.insert(pubkey.to_owned(), peer).is_some() {
                return Err(format!("peer {pubkey} is listed twice"));
            }
        }
        Ok(state)
    }
}

fn parse_floor(value: &JsonValue) -> Option<FundingFloor> {
    let unopened = value.get("unopened")?.as_array()?.iter().map(|peer| {
        Some((
            peer.get("pubkey")?.as_str()?.to_owned(),
            peer.get("capacity_sats")?.as_u64()?,
        ))
    });
    Some(FundingFloor {
        min_spendable_sats: value.get("min_spendable_sats")?.as_u64()?,
        unopened: unopened.collect::<Option<_>>()?,
    })
}

// Linux's values, which differ by architecture: include/uapi/asm-generic/fcntl.h and
// arch/arm64/include/uapi/asm/fcntl.h.
#[cfg(target_arch = "x86_64")]
const O_NOFOLLOW: i32 = 0o400_000;
#[cfg(target_arch = "aarch64")]
const O_NOFOLLOW: i32 = 0o100_000;
#[cfg(not(any(target_arch = "x86_64", target_arch = "aarch64")))]
compile_error!("O_NOFOLLOW is not known for this architecture: add its value");
/// What `open` fails with under `O_NOFOLLOW` on a symlink.
const ELOOP: i32 = 40;

fn nofollow() -> OpenOptions {
    let mut options = File::options();
    options.custom_flags(O_NOFOLLOW);
    options
}

/// The state directory, locked for as long as this lives.
#[derive(Debug)]
pub struct Store {
    dir: PathBuf,
    dir_file: File,
    _lock: File,
}

fn symlinked(path: PathBuf) -> RunError {
    RunError::StateIo {
        operation: "use",
        path,
        cause: "it is a symlink".into(),
    }
}

fn io(operation: &'static str, path: &Path) -> impl FnOnce(std::io::Error) -> RunError {
    let path = path.to_owned();
    move |e| {
        if e.raw_os_error() == Some(ELOOP) {
            symlinked(path)
        } else {
            RunError::StateIo {
                operation,
                path,
                cause: e.to_string(),
            }
        }
    }
}

/// Whether `path` exists, refusing a symlink.
fn present(path: &Path) -> Result<bool, RunError> {
    match fs::symlink_metadata(path) {
        Ok(meta) if meta.is_symlink() => Err(symlinked(path.to_owned())),
        Ok(_) => Ok(true),
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(false),
        Err(e) => Err(io("stat", path)(e)),
    }
}

impl Store {
    pub fn open(dir: &Path) -> Result<Self, RunError> {
        // A trailing slash would make the symlink checks look at the target.
        let dir: PathBuf = dir.components().collect();
        present(&dir)?;
        DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir)
            .map_err(io("create", &dir))?;
        let dir_file = nofollow().read(true).open(&dir).map_err(io("open", &dir))?;
        dir_file
            .set_permissions(fs::Permissions::from_mode(0o700))
            .map_err(io("restrict", &dir))?;
        let path = dir.join("lock");
        let lock = nofollow()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(&path)
            .map_err(io("open", &path))?;
        match lock.try_lock() {
            Ok(()) => Ok(Self {
                dir,
                dir_file,
                _lock: lock,
            }),
            Err(TryLockError::WouldBlock) => Err(RunError::LockBusy { path }),
            Err(TryLockError::Error(e)) => Err(io("lock", &path)(e)),
        }
    }

    fn path(&self) -> PathBuf {
        self.dir.join("state.json")
    }

    /// The saved state, or a fresh one where none was saved.
    pub fn load(&self) -> Result<State, RunError> {
        let path = self.path();
        let mut file = match nofollow().read(true).open(&path) {
            Ok(file) => file,
            Err(e) if e.kind() == ErrorKind::NotFound => return Ok(State::default()),
            Err(e) => return Err(io("open", &path)(e)),
        };
        let mut bytes = Vec::new();
        file.read_to_end(&mut bytes).map_err(io("read", &path))?;
        String::from_utf8(bytes)
            .map_err(|e| e.to_string())
            .and_then(|text| State::parse(&text))
            .map_err(|detail| RunError::CorruptState { path, detail })
    }

    /// Replaces the file: after a crash it holds the old state or the new one.
    pub fn save(&self, state: &State) -> Result<(), RunError> {
        let path = self.path();
        present(&path)?;
        let tmp = self.dir.join("state.json.tmp");
        if present(&tmp)? {
            fs::remove_file(&tmp).map_err(io("remove", &tmp))?;
        }
        let mut file = nofollow()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(io("create", &tmp))?;
        writeln!(file, "{}", state.to_json())
            .map_err(io("write", &tmp))
            .and_then(|()| file.sync_all().map_err(io("sync", &tmp)))
            .and_then(|()| fs::rename(&tmp, &path).map_err(io("replace", &path)))
            .inspect_err(|_| {
                // The failure above is the one to report.
                let _ = fs::remove_file(&tmp);
            })?;
        self.dir_file.sync_all().map_err(io("sync", &self.dir))
    }
}

#[cfg(test)]
mod tests;
