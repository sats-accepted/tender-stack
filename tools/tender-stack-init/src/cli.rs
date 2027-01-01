//! Spec: specs/deployment-and-bootstrap.md: the command line of `tender-stack init` as a pure function of its arguments.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fmt;
use std::path::PathBuf;

use crate::detect::Downgrade;
use crate::model::*;
use crate::scaffold::{Git, Overwrite, Target};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Help,
    Version,
    Skill,
    /// `--json`, which takes the deployment from the flags alone.
    Report {
        deployment: Box<Deployment>,
        target: Target,
        downgrade: Downgrade,
    },
    Write {
        source: Source,
        target: Target,
        downgrade: Downgrade,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Source {
    Flags(Box<Deployment>),
    Questions,
}

/// No variant holds a secret flag's path, an unknown flag's value or a stray argument.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CliError {
    UnknownFlag {
        name: String,
    },
    UnexpectedPositional {
        position: usize,
    },
    NonUtf8Argument {
        position: usize,
    },
    MissingValue {
        flag: &'static str,
    },
    UnexpectedValue {
        flag: &'static str,
    },
    InvalidValue {
        flag: &'static str,
        value: String,
        expected: &'static str,
    },
    DuplicateFlag {
        flag: &'static str,
    },
    MissingFlag {
        flag: &'static str,
    },
    MissingLsps2Term {
        flag: &'static str,
    },
    FlagNotAllowedForProfile {
        flag: &'static str,
        profile: ProfileKind,
    },
    ConflictingFlags {
        first: &'static str,
        second: &'static str,
    },
    FlagRequires {
        flag: &'static str,
        requires: &'static str,
    },
    MissingTarget,
    InvalidPeer {
        value: String,
        problem: PeerSyntax,
    },
    DuplicateLabel {
        name: String,
    },
}

/// Why a `--peer` value does not parse.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PeerSyntax {
    MissingCapacity,
    NotSats { key: &'static str },
    NotBool { key: &'static str },
    NotKeyValue { part: String },
    UnknownKey { key: String },
    DuplicateKey { key: &'static str },
}

impl fmt::Display for PeerSyntax {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingCapacity => f.write_str("the capacity in sats is missing"),
            Self::NotSats { key } => write!(f, "{key} is not a number of sats"),
            Self::NotBool { key } => write!(f, "{key} is not true or false"),
            Self::NotKeyValue { part } => write!(f, "{part:?} is not key=value"),
            Self::UnknownKey { key } => write!(f, "{key:?} is not announce or min"),
            Self::DuplicateKey { key } => write!(f, "{key} is given more than once"),
        }
    }
}

impl fmt::Display for CliError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownFlag { name } => write!(f, "unknown flag {name}"),
            Self::UnexpectedPositional { position } => {
                write!(f, "unexpected argument at position {position}")
            }
            Self::NonUtf8Argument { position } => {
                write!(f, "argument at position {position} is not UTF-8")
            }
            Self::MissingValue { flag } => write!(f, "{flag} takes a value"),
            Self::UnexpectedValue { flag } => write!(f, "{flag} takes no value"),
            Self::InvalidValue {
                flag,
                value,
                expected,
            } => write!(f, "{flag} takes {expected}, not {value:?}"),
            Self::DuplicateFlag { flag } => write!(f, "{flag} is given more than once"),
            Self::MissingFlag { flag } => write!(f, "{flag} is required"),
            Self::MissingLsps2Term { flag } => write!(
                f,
                "profile full-lsp requires {flag}, or --lsps2-preset default"
            ),
            Self::FlagNotAllowedForProfile { flag, profile } => {
                write!(f, "{flag} is not allowed with profile {profile}")
            }
            Self::ConflictingFlags { first, second } => {
                write!(f, "{first} conflicts with {second}")
            }
            Self::FlagRequires { flag, requires } => write!(f, "{flag} requires {requires}"),
            Self::MissingTarget => f.write_str("name the directory to create, or pass --toml-only"),
            Self::DuplicateLabel { name } => {
                write!(f, "--metrics-label names {name:?} more than once")
            }
            Self::InvalidPeer { value, problem } => write!(
                f,
                "--peer takes <uri>,<capacity_sats>[,announce=<bool>][,min=<sats>], not {value:?}: {problem}"
            ),
        }
    }
}

impl std::error::Error for CliError {}

impl CliError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::UnknownFlag { .. } => "unknown_flag",
            Self::UnexpectedPositional { .. } => "unexpected_positional",
            Self::NonUtf8Argument { .. } => "non_utf8_argument",
            Self::MissingValue { .. } => "missing_value",
            Self::UnexpectedValue { .. } => "unexpected_value",
            Self::InvalidValue { .. } => "invalid_value",
            Self::DuplicateFlag { .. } => "duplicate_flag",
            Self::MissingFlag { .. } => "missing_flag",
            Self::MissingLsps2Term { .. } => "missing_lsps2_term",
            Self::FlagNotAllowedForProfile { .. } => "flag_not_allowed_for_profile",
            Self::ConflictingFlags { .. } => "conflicting_flags",
            Self::FlagRequires { .. } => "flag_requires",
            Self::MissingTarget => "missing_target",
            Self::InvalidPeer { .. } => "invalid_peer",
            Self::DuplicateLabel { .. } => "duplicate_label",
        }
    }

    /// The flag at fault, if the error is about one.
    pub fn field(&self) -> Option<&str> {
        match self {
            Self::UnknownFlag { name } => Some(name),
            Self::MissingValue { flag }
            | Self::UnexpectedValue { flag }
            | Self::InvalidValue { flag, .. }
            | Self::DuplicateFlag { flag }
            | Self::MissingFlag { flag }
            | Self::MissingLsps2Term { flag }
            | Self::FlagNotAllowedForProfile { flag, .. }
            | Self::FlagRequires { flag, .. } => Some(flag),
            Self::ConflictingFlags { first, .. } => Some(first),
            Self::InvalidPeer { .. } => Some("--peer"),
            Self::DuplicateLabel { .. } => Some("--metrics-label"),
            Self::UnexpectedPositional { .. }
            | Self::NonUtf8Argument { .. }
            | Self::MissingTarget => None,
        }
    }
}

/// What `--skill` prints.
pub const SKILL: &str = include_str!(env!("TENDER_STACK_SKILL_PATH"));

/// Read before `parse`, so that a command line it refuses is reported as JSON too.
pub fn wants_json(args: &[OsString]) -> bool {
    args.iter()
        .filter_map(|a| a.to_str())
        .any(|a| a == "--json" || a.starts_with("--json="))
}

pub const HELP: &str = "\
Usage: tender-stack init <dir> [flags]
       tender-stack init --toml-only [path|-] [flags]

Asks for a deployment and creates its repository in <dir>, or writes the
tender-stack.toml (specs/deployment-and-bootstrap.md) alone, to tender-stack.toml unless a path or - for stdout is given.
Secrets are named by the path of a file outside /nix/store, never given.
AI agents: run tender-stack skill first for the agent deployment workflow.

  --force                 replace tender-stack.toml, adding any missing template file
  --allow-fork-downgrade  with --force: replace full-lsp with a node (fresh state only;
                          upstream ldk-server refuses to start on existing fork state)
  --no-git                leave git alone
  --non-interactive       take the deployment from the flags below
  --json                  with --non-interactive: report the result as JSON
  --skill                 print the deployment workflow for AI agents

  --profile <private-node|routing-node|wallet-backend|full-lsp>
      wallet-backend: zero-sats server for self-custodial ldk-node wallets
  --network <mainnet|mutinynet|testnet4|signet|regtest>
  --hostname <name>  --no-hardened  --help  --version

bitcoind:
  --bitcoind-txindex  --bitcoind-db-cache <MiB>  --bitcoind-p2p-listen
  --bitcoind-p2p-port <port>  --bitcoind-p2p-bind <ip>*
  --bitcoind-p2p-firewall-interface <iface>*

node (not wallet-backend; no alias or address on private-node):
  --alias <name>  --announcement-address <addr>*  --node-bind <ip>
  --node-firewall-interface <iface>*  --node-log-level <Off|Error|Warn|Info|Debug|Trace>
  --peer <pubkey@host:port>,<capacity_sats>[,announce=<bool>][,min=<sats>]*

LSPS2 (full-lsp):
  --lsps2-preset default  --lsps2-advertise  --lsps2-opening-fee-ppm <n>
  --lsps2-min-opening-fee-msat <n>  --lsps2-min-payment-size-msat <n>
  --lsps2-max-payment-size-msat <n>  --lsps2-over-provisioning-ppm <n>
  --lsps2-min-channel-lifetime <blocks>  --lsps2-max-client-to-self-delay <blocks>
  --lsps2-client-trusts-lsp  --lsps2-keep-client-reserve
  --lsps2-existing-client-buys <open|splice_or_fail|splice_or_open>
  --lsps2-inbound-splice-min-depth <confirmations>

wallet backend, backups and proxy (wallet-backend and full-lsp):
  --fulcrum  --rgs | --no-rgs  --rgs-peer <pubkey@host:port>*
  --backup-posix <dir>  --backup-passphrase-file <path>
  --acknowledge-no-backup (disposable setups only)
  --backup-s3-bucket <b>  --backup-s3-endpoint <host[:port]>  --backup-s3-region <r>
  --backup-s3-key-file <path>  --backup-s3-secret-key-file <path>
  --backup-s3-uri-style <host|path>  --backup-s3-path-prefix </prefix>
  --proxy-bind <ip>*  --proxy-firewall-interface <iface>*
  --proxy-http-redirect | --no-proxy-http-redirect
  --proxy-acme-email <email>  --proxy-acme-accept-terms
  --proxy-acme-dns-provider <name>  --proxy-acme-env-file <path>  --proxy-manual-tls
  --proxy-vss-domain <d>  --proxy-vss-max-body-size <bytes>
  --proxy-vss-cert <path>  --proxy-vss-key <path>
  --proxy-esplora-domain <d>  --proxy-esplora-cert <path>  --proxy-esplora-key <path>
  --proxy-rgs-domain <d>  --proxy-rgs-cert <path>  --proxy-rgs-key <path>

metrics (any of these writes [metrics]):
  --metrics  --metrics-port <port>  --metrics-remote-write-url <url>
  --metrics-bearer-token-file <path>  --metrics-scrape-interval <n(s|m|h)>
  --metrics-max-disk-usage <n(KB|MB|GB|TB|KiB|MiB|GiB|TiB)>
  --metrics-label <key=value>*

* may be repeated.
";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Arity {
    Switch,
    Value,
    Repeated,
    OptionalValue,
}

/// The profiles a flag applies to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Scope {
    Any,
    Node,
    AnnouncedNode,
    Lsps2,
    WalletStack,
}

impl Scope {
    fn allows(self, profile: ProfileKind) -> bool {
        use ProfileKind::*;
        match self {
            Self::Any => true,
            Self::Node => profile != WalletBackend,
            Self::AnnouncedNode => matches!(profile, RoutingNode | FullLsp),
            Self::Lsps2 => profile == FullLsp,
            Self::WalletStack => matches!(profile, WalletBackend | FullLsp),
        }
    }
}

struct Flag {
    name: &'static str,
    arity: Arity,
    scope: Scope,
}

macro_rules! flags {
    ($($name:literal $arity:ident $scope:ident),+ $(,)?) => {
        const FLAGS: &[Flag] = &[
            $(Flag { name: $name, arity: Arity::$arity, scope: Scope::$scope }),+
        ];
    };
}

flags! {
    "--help" Switch Any,
    "--version" Switch Any,
    "--skill" Switch Any,
    "--json" Switch Any,
    "--non-interactive" Switch Any,
    "--force" Switch Any,
    "--no-git" Switch Any,
    "--allow-fork-downgrade" Switch Any,
    "--toml-only" OptionalValue Any,
    "--profile" Value Any,
    "--network" Value Any,
    "--hostname" Value Any,
    "--no-hardened" Switch Any,
    "--bitcoind-txindex" Switch Any,
    "--bitcoind-db-cache" Value Any,
    "--bitcoind-p2p-listen" Switch Any,
    "--bitcoind-p2p-port" Value Any,
    "--bitcoind-p2p-bind" Repeated Any,
    "--bitcoind-p2p-firewall-interface" Repeated Any,
    "--alias" Value AnnouncedNode,
    "--announcement-address" Repeated AnnouncedNode,
    "--node-bind" Value Node,
    "--node-firewall-interface" Repeated Node,
    "--node-log-level" Value Node,
    "--peer" Repeated Node,
    "--lsps2-preset" Value Lsps2,
    "--lsps2-advertise" Switch Lsps2,
    "--lsps2-opening-fee-ppm" Value Lsps2,
    "--lsps2-min-opening-fee-msat" Value Lsps2,
    "--lsps2-min-payment-size-msat" Value Lsps2,
    "--lsps2-max-payment-size-msat" Value Lsps2,
    "--lsps2-over-provisioning-ppm" Value Lsps2,
    "--lsps2-min-channel-lifetime" Value Lsps2,
    "--lsps2-max-client-to-self-delay" Value Lsps2,
    "--lsps2-client-trusts-lsp" Switch Lsps2,
    "--lsps2-keep-client-reserve" Switch Lsps2,
    "--lsps2-existing-client-buys" Value Lsps2,
    "--lsps2-inbound-splice-min-depth" Value Lsps2,
    "--fulcrum" Switch WalletStack,
    "--rgs" Switch WalletStack,
    "--no-rgs" Switch WalletStack,
    "--rgs-peer" Repeated WalletStack,
    "--backup-posix" Value WalletStack,
    "--backup-passphrase-file" Value WalletStack,
    "--acknowledge-no-backup" Switch WalletStack,
    "--backup-s3-bucket" Value WalletStack,
    "--backup-s3-endpoint" Value WalletStack,
    "--backup-s3-region" Value WalletStack,
    "--backup-s3-key-file" Value WalletStack,
    "--backup-s3-secret-key-file" Value WalletStack,
    "--backup-s3-uri-style" Value WalletStack,
    "--backup-s3-path-prefix" Value WalletStack,
    "--proxy-bind" Repeated WalletStack,
    "--proxy-firewall-interface" Repeated WalletStack,
    "--proxy-http-redirect" Switch WalletStack,
    "--no-proxy-http-redirect" Switch WalletStack,
    "--proxy-acme-email" Value WalletStack,
    "--proxy-acme-accept-terms" Switch WalletStack,
    "--proxy-acme-dns-provider" Value WalletStack,
    "--proxy-acme-env-file" Value WalletStack,
    "--proxy-manual-tls" Switch WalletStack,
    "--proxy-vss-domain" Value WalletStack,
    "--proxy-vss-max-body-size" Value WalletStack,
    "--proxy-vss-cert" Value WalletStack,
    "--proxy-vss-key" Value WalletStack,
    "--proxy-esplora-domain" Value WalletStack,
    "--proxy-esplora-cert" Value WalletStack,
    "--proxy-esplora-key" Value WalletStack,
    "--proxy-rgs-domain" Value WalletStack,
    "--proxy-rgs-cert" Value WalletStack,
    "--proxy-rgs-key" Value WalletStack,
    "--metrics" Switch Any,
    "--metrics-port" Value Any,
    "--metrics-remote-write-url" Value Any,
    "--metrics-bearer-token-file" Value Any,
    "--metrics-scrape-interval" Value Any,
    "--metrics-max-disk-usage" Value Any,
    "--metrics-label" Repeated Any,
}

/// The flags as given, in order, each at most once unless it repeats.
struct Given(Vec<(&'static Flag, String)>);

impl Given {
    fn has(&self, name: &str) -> bool {
        self.0.iter().any(|(f, _)| f.name == name)
    }

    fn get(&self, name: &str) -> Option<String> {
        self.0
            .iter()
            .find(|(f, _)| f.name == name)
            .map(|(_, v)| v.clone())
    }

    fn list(&self, name: &str) -> Option<Vec<String>> {
        let values: Vec<String> = self
            .0
            .iter()
            .filter(|(f, _)| f.name == name)
            .map(|(_, v)| v.clone())
            .collect();
        (!values.is_empty()).then_some(values)
    }

    fn switch(&self, name: &str) -> Option<bool> {
        self.has(name).then_some(true)
    }

    fn first(&self, matches: impl Fn(&str) -> bool) -> Option<&'static str> {
        self.0.iter().map(|(f, _)| f.name).find(|n| matches(n))
    }

    fn parsed<T>(
        &self,
        flag: &'static str,
        expected: &'static str,
        parse: impl Fn(&str) -> Option<T>,
    ) -> Result<Option<T>, CliError> {
        self.get(flag)
            .map(|value| {
                parse(&value).ok_or(CliError::InvalidValue {
                    flag,
                    value,
                    expected,
                })
            })
            .transpose()
    }

    fn number<T: std::str::FromStr>(
        &self,
        flag: &'static str,
        expected: &'static str,
    ) -> Result<Option<T>, CliError> {
        self.parsed(flag, expected, |v| v.parse().ok())
    }

    fn u32(&self, flag: &'static str) -> Result<Option<u32>, CliError> {
        self.number(flag, "an integer from 0 to 4294967295")
    }

    fn msat(&self, flag: &'static str) -> Result<Option<i64>, CliError> {
        self.number(flag, "a number of millisatoshis")
    }
}

/// The name of an unknown flag, cut before anything that could be its value.
fn flag_name(argument: &str) -> String {
    let body = argument.strip_prefix("--").unwrap_or(argument);
    let end = body
        .find(|c: char| !(c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'))
        .unwrap_or(body.len());
    format!("--{}", &body[..end])
}

pub fn parse(args: impl IntoIterator<Item = OsString>) -> Result<Command, CliError> {
    let mut args = args.into_iter().enumerate().map(|(i, a)| {
        a.into_string()
            .map_err(|_| CliError::NonUtf8Argument { position: i + 1 })
            .map(|a| (i + 1, a))
    });
    let mut given = Given(Vec::new());
    let mut directory = None;
    let mut pending = args.next().transpose()?;
    while let Some((position, argument)) = pending.take() {
        pending = args.next().transpose()?;
        if !argument.starts_with("--") {
            // Single-dash arguments too: a short flag could carry its value attached.
            if directory.is_some() || (argument.starts_with('-') && argument != "-") {
                return Err(CliError::UnexpectedPositional { position });
            }
            directory = Some(argument);
            continue;
        }
        let (name, attached) = match argument.split_once('=') {
            Some((name, value)) => (name, Some(value.to_owned())),
            None => (argument.as_str(), None),
        };
        let Some(flag) = FLAGS.iter().find(|f| f.name == name) else {
            return Err(CliError::UnknownFlag {
                name: flag_name(name),
            });
        };
        if flag.arity == Arity::Switch && attached.is_some() {
            return Err(CliError::UnexpectedValue { flag: flag.name });
        }
        match flag.name {
            "--help" => return Ok(Command::Help),
            "--version" => return Ok(Command::Version),
            "--skill" => return Ok(Command::Skill),
            _ => {}
        }
        if flag.arity != Arity::Repeated && given.has(flag.name) {
            return Err(CliError::DuplicateFlag { flag: flag.name });
        }
        let next_is_value = |next: &(usize, String)| next.1 == "-" || !next.1.starts_with('-');
        let value = match (flag.arity, attached) {
            (Arity::Switch, _) => String::new(),
            (_, Some(value)) => value,
            (Arity::OptionalValue, None) => match pending.take() {
                Some(next) if next_is_value(&next) => {
                    pending = args.next().transpose()?;
                    next.1
                }
                other => {
                    pending = other;
                    "tender-stack.toml".to_owned()
                }
            },
            (Arity::Value | Arity::Repeated, None) => match pending.take() {
                // A lone dash starts a negative number, which the value's parser judges.
                Some(next) if !next.1.starts_with("--") => {
                    pending = args.next().transpose()?;
                    next.1
                }
                _ => return Err(CliError::MissingValue { flag: flag.name }),
            },
        };
        given.0.push((flag, value));
    }
    command(&given, directory)
}

/// The flags that say where and how to write, not what.
const MODE_FLAGS: [&str; 6] = [
    "--toml-only",
    "--non-interactive",
    "--force",
    "--no-git",
    "--allow-fork-downgrade",
    "--json",
];

fn command(given: &Given, directory: Option<String>) -> Result<Command, CliError> {
    let target = target(given, directory)?;
    if given.has("--allow-fork-downgrade") && !given.has("--force") {
        return Err(CliError::FlagRequires {
            flag: "--allow-fork-downgrade",
            requires: "--force",
        });
    }
    let downgrade = if given.has("--allow-fork-downgrade") {
        Downgrade::Allow
    } else {
        Downgrade::Refuse
    };
    if given.has("--json") {
        if !given.has("--non-interactive") {
            return Err(CliError::FlagRequires {
                flag: "--json",
                requires: "--non-interactive",
            });
        }
        if target == Target::Stdout {
            return Err(CliError::ConflictingFlags {
                first: "--json",
                second: "--toml-only -",
            });
        }
        return Ok(Command::Report {
            deployment: Box::new(deployment(given)?),
            target,
            downgrade,
        });
    }
    let source = if given.has("--non-interactive") {
        Source::Flags(Box::new(deployment(given)?))
    } else if let Some(flag) = given.first(|n| !MODE_FLAGS.contains(&n)) {
        return Err(CliError::FlagRequires {
            flag,
            requires: "--non-interactive",
        });
    } else {
        Source::Questions
    };
    Ok(Command::Write {
        source,
        target,
        downgrade,
    })
}

fn target(given: &Given, directory: Option<String>) -> Result<Target, CliError> {
    let overwrite = if given.has("--force") {
        Overwrite::Force
    } else {
        Overwrite::Refuse
    };
    let Some(output) = given.get("--toml-only") else {
        return match directory {
            Some(dir) if !dir.is_empty() => Ok(Target::Repository {
                dir: PathBuf::from(dir),
                overwrite,
                git: if given.has("--no-git") {
                    Git::Skip
                } else {
                    Git::Stage
                },
            }),
            _ => Err(CliError::MissingTarget),
        };
    };
    if directory.is_some() {
        return Err(CliError::ConflictingFlags {
            first: "[dir]",
            second: "--toml-only",
        });
    }
    if given.has("--no-git") {
        return Err(CliError::ConflictingFlags {
            first: "--no-git",
            second: "--toml-only",
        });
    }
    match output.as_str() {
        "-" if overwrite == Overwrite::Force => Err(CliError::ConflictingFlags {
            first: "--force",
            second: "--toml-only -",
        }),
        "-" => Ok(Target::Stdout),
        "" => Err(CliError::MissingValue {
            flag: "--toml-only",
        }),
        path => Ok(Target::File {
            path: PathBuf::from(path),
            overwrite,
        }),
    }
}

fn deployment(given: &Given) -> Result<Deployment, CliError> {
    let profile = given
        .parsed("--profile", "a profile name", ProfileKind::parse)?
        .ok_or(CliError::MissingFlag { flag: "--profile" })?;
    let network = given
        .parsed("--network", "a network name", Network::parse)?
        .ok_or(CliError::MissingFlag { flag: "--network" })?;
    if let Some((flag, _)) = given.0.iter().find(|(f, _)| !f.scope.allows(profile)) {
        return Err(CliError::FlagNotAllowedForProfile {
            flag: flag.name,
            profile,
        });
    }
    conflicts(given)?;
    requirements(given)?;

    let p2p_given = given.first(|n| n.starts_with("--bitcoind-p2p-")).is_some();
    let bitcoind = BitcoindConfig {
        txindex: given.switch("--bitcoind-txindex"),
        db_cache: given.number("--bitcoind-db-cache", "a number of MiB")?,
        p2p: p2p_given
            .then(|| {
                Ok(BitcoindP2pConfig {
                    listen: given.switch("--bitcoind-p2p-listen"),
                    port: given.number("--bitcoind-p2p-port", "a port")?,
                    bind: given.list("--bitcoind-p2p-bind"),
                    firewall_interfaces: given.list("--bitcoind-p2p-firewall-interface"),
                })
            })
            .transpose()?,
    };
    Ok(Deployment {
        network,
        host: HostConfig {
            hostname: given.get("--hostname"),
            hardened: !given.has("--no-hardened"),
        },
        bitcoind,
        profile: profile_config(given, profile)?,
        metrics: metrics(given)?,
    })
}

fn metrics(given: &Given) -> Result<Option<MetricsConfig>, CliError> {
    if given.first(|n| n.starts_with("--metrics")).is_none() {
        return Ok(None);
    }
    let mut external_labels = BTreeMap::new();
    for label in given.list("--metrics-label").unwrap_or_default() {
        let Some((name, value)) = label.split_once('=') else {
            return Err(CliError::InvalidValue {
                flag: "--metrics-label",
                value: label,
                expected: "key=value",
            });
        };
        if external_labels
            .insert(name.to_owned(), value.to_owned())
            .is_some()
        {
            return Err(CliError::DuplicateLabel {
                name: name.to_owned(),
            });
        }
    }
    Ok(Some(MetricsConfig {
        node_exporter_port: given.number("--metrics-port", "a port")?,
        remote_write_url: given.get("--metrics-remote-write-url"),
        remote_write_bearer_token_file: given.get("--metrics-bearer-token-file"),
        scrape_interval: given.get("--metrics-scrape-interval"),
        max_disk_usage_per_url: given.get("--metrics-max-disk-usage"),
        external_labels,
    }))
}

type Matcher = fn(&str) -> bool;

fn conflicts(given: &Given) -> Result<(), CliError> {
    let pairs: [(&'static str, Matcher); 5] = [
        ("--proxy-manual-tls", |n| n.starts_with("--proxy-acme-")),
        ("--backup-posix", |n| n.starts_with("--backup-s3-")),
        ("--acknowledge-no-backup", |n| {
            n == "--backup-posix"
                || n == "--backup-passphrase-file"
                || n.starts_with("--backup-s3-")
        }),
        ("--rgs", |n| n == "--no-rgs"),
        ("--proxy-http-redirect", |n| n == "--no-proxy-http-redirect"),
    ];
    for (first, other) in pairs {
        if given.has(first)
            && let Some(second) = given.first(other)
        {
            return Err(CliError::ConflictingFlags { first, second });
        }
    }
    Ok(())
}

const S3_REQUIRED: [&str; 6] = [
    "--backup-s3-bucket",
    "--backup-s3-endpoint",
    "--backup-s3-region",
    "--backup-s3-key-file",
    "--backup-s3-secret-key-file",
    "--backup-s3-path-prefix",
];

fn requirements(given: &Given) -> Result<(), CliError> {
    for (flag, requires) in [
        ("--proxy-vss-cert", "--proxy-vss-domain"),
        ("--proxy-vss-key", "--proxy-vss-domain"),
        ("--proxy-vss-max-body-size", "--proxy-vss-domain"),
        ("--proxy-esplora-cert", "--proxy-esplora-domain"),
        ("--proxy-esplora-key", "--proxy-esplora-domain"),
        ("--proxy-rgs-cert", "--proxy-rgs-domain"),
        ("--proxy-rgs-key", "--proxy-rgs-domain"),
    ] {
        if given.has(flag) && !given.has(requires) {
            return Err(CliError::FlagRequires { flag, requires });
        }
    }
    if let Some(flag) = given.first(|n| n.starts_with("--backup-s3-")) {
        for requires in S3_REQUIRED.into_iter().chain(["--backup-passphrase-file"]) {
            if !given.has(requires) {
                return Err(CliError::FlagRequires { flag, requires });
            }
        }
    } else if given.has("--backup-passphrase-file") && !given.has("--backup-posix") {
        return Err(CliError::FlagRequires {
            flag: "--backup-passphrase-file",
            requires: "--backup-posix or --backup-s3-bucket",
        });
    }
    Ok(())
}

fn profile_config(given: &Given, profile: ProfileKind) -> Result<ProfileConfig, CliError> {
    let listener = NodeListener {
        bind_address: given.get("--node-bind"),
        firewall_interfaces: given.list("--node-firewall-interface"),
        log_level: given.parsed("--node-log-level", "a log level", LogLevel::parse)?,
    };
    let announcement_addresses = given.list("--announcement-address");
    let peers = given
        .list("--peer")
        .unwrap_or_default()
        .into_iter()
        .map(peer)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(match profile {
        ProfileKind::PrivateNode => {
            ProfileConfig::PrivateNode(PrivateNodeConfig { listener, peers })
        }
        ProfileKind::RoutingNode => ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: given
                .get("--alias")
                .ok_or(CliError::MissingFlag { flag: "--alias" })?,
            announcement_addresses,
            listener,
            peers,
        }),
        ProfileKind::WalletBackend => ProfileConfig::WalletBackend(wallet_stack(given)?),
        ProfileKind::FullLsp => ProfileConfig::FullLsp(FullLspConfig {
            alias: given.get("--alias"),
            announcement_addresses,
            listener,
            lsps2: lsps2(given)?,
            stack: wallet_stack(given)?,
            peers,
        }),
    })
}

fn peer(value: String) -> Result<Peer, CliError> {
    peer_fields(&value).map_err(|problem| CliError::InvalidPeer { value, problem })
}

fn peer_fields(value: &str) -> Result<Peer, PeerSyntax> {
    let sats = |key, text: &str| text.parse::<u64>().map_err(|_| PeerSyntax::NotSats { key });
    let mut parts = value.split(',');
    let uri = parts.next().unwrap_or_default().to_owned();
    let capacity = parts.next().ok_or(PeerSyntax::MissingCapacity)?;
    let capacity_sats = sats("capacity_sats", capacity)?;
    let (mut announce, mut min) = (None, None);
    for part in parts {
        let (key, text) = part
            .split_once('=')
            .ok_or_else(|| PeerSyntax::NotKeyValue {
                part: part.to_owned(),
            })?;
        let (key, repeated) = match key {
            "min" => ("min", min.replace(sats("min", text)?).is_some()),
            "announce" => {
                let flag = text
                    .parse::<bool>()
                    .map_err(|_| PeerSyntax::NotBool { key: "announce" })?;
                ("announce", announce.replace(flag).is_some())
            }
            _ => {
                return Err(PeerSyntax::UnknownKey {
                    key: key.to_owned(),
                });
            }
        };
        if repeated {
            return Err(PeerSyntax::DuplicateKey { key });
        }
    }
    Ok(Peer {
        uri,
        capacity_sats,
        announce,
        min_channel_sats: min,
    })
}

fn lsps2(given: &Given) -> Result<Lsps2Config, CliError> {
    let preset = given.parsed("--lsps2-preset", "default", |v| {
        (v == "default").then(Lsps2Config::default_preset)
    })?;
    let ppm = |flag, fallback: Option<u32>| {
        given
            .u32(flag)?
            .or(fallback)
            .ok_or(CliError::MissingLsps2Term { flag })
    };
    let msat = |flag, fallback: Option<i64>| {
        given
            .msat(flag)?
            .or(fallback)
            .ok_or(CliError::MissingLsps2Term { flag })
    };
    let p = preset.as_ref();
    Ok(Lsps2Config {
        advertise_service: given.has("--lsps2-advertise"),
        opening_fee_ppm: ppm("--lsps2-opening-fee-ppm", p.map(|p| p.opening_fee_ppm))?,
        min_opening_fee_msat: msat(
            "--lsps2-min-opening-fee-msat",
            p.map(|p| p.min_opening_fee_msat),
        )?,
        min_payment_size_msat: msat(
            "--lsps2-min-payment-size-msat",
            p.map(|p| p.min_payment_size_msat),
        )?,
        max_payment_size_msat: msat(
            "--lsps2-max-payment-size-msat",
            p.map(|p| p.max_payment_size_msat),
        )?,
        over_provisioning_ppm: ppm(
            "--lsps2-over-provisioning-ppm",
            p.map(|p| p.over_provisioning_ppm),
        )?,
        min_channel_lifetime: given.u32("--lsps2-min-channel-lifetime")?,
        max_client_to_self_delay: given.u32("--lsps2-max-client-to-self-delay")?,
        client_trusts_lsp: given.switch("--lsps2-client-trusts-lsp"),
        disable_client_reserve: given.has("--lsps2-keep-client-reserve").then_some(false),
        existing_client_buys: given.parsed(
            "--lsps2-existing-client-buys",
            "open, splice_or_fail or splice_or_open",
            ExistingClientBuys::parse,
        )?,
        inbound_splice_min_depth: given.u32("--lsps2-inbound-splice-min-depth")?,
    })
}

fn wallet_stack(given: &Given) -> Result<WalletStack, CliError> {
    let wallet = WalletBackendConfig {
        fulcrum_enable: given.has("--fulcrum"),
        rgs_enable: given
            .switch("--rgs")
            .or_else(|| given.has("--no-rgs").then_some(false)),
        rgs_peers: given.list("--rgs-peer"),
    };
    Ok(WalletStack {
        wallet,
        backup: backup(given)?,
        proxy: proxy(given)?,
    })
}

fn backup(given: &Given) -> Result<Option<BackupConfig>, CliError> {
    if given.has("--acknowledge-no-backup") {
        return Ok(Some(BackupConfig::AcknowledgedNone));
    }
    if let Some(directory) = given.get("--backup-posix") {
        return Ok(Some(BackupConfig::Posix {
            directory,
            encryption_passphrase_file: given.get("--backup-passphrase-file"),
        }));
    }
    if given.first(|n| n.starts_with("--backup-s3-")).is_none() {
        return Ok(None);
    }
    let required = |flag| given.get(flag).ok_or(CliError::MissingFlag { flag });
    Ok(Some(BackupConfig::S3(S3Backup {
        passphrase_file: required("--backup-passphrase-file")?,
        bucket: required("--backup-s3-bucket")?,
        endpoint: required("--backup-s3-endpoint")?,
        region: required("--backup-s3-region")?,
        key_file: required("--backup-s3-key-file")?,
        secret_key_file: required("--backup-s3-secret-key-file")?,
        uri_style: given
            .parsed("--backup-s3-uri-style", "host or path", S3UriStyle::parse)?
            .unwrap_or(S3UriStyle::Host),
        path_prefix: required("--backup-s3-path-prefix")?,
    })))
}

fn proxy(given: &Given) -> Result<Option<ProxyConfig>, CliError> {
    if given
        .first(|n| n.starts_with("--proxy-") || n == "--no-proxy-http-redirect")
        .is_none()
    {
        return Ok(None);
    }
    let vhost = |domain, certificate, key| {
        given.get(domain).map(|domain| VhostConfig {
            domain,
            ssl_certificate: given.get(certificate),
            ssl_certificate_key: given.get(key),
        })
    };
    let vss = vhost("--proxy-vss-domain", "--proxy-vss-cert", "--proxy-vss-key")
        .map(|vhost| {
            Ok(VssVhostConfig {
                vhost,
                max_request_body_size: given
                    .number("--proxy-vss-max-body-size", "a number of bytes")?,
            })
        })
        .transpose()?;
    let tls = if given.has("--proxy-manual-tls") {
        ProxyTls::Manual
    } else {
        ProxyTls::Acme {
            email: given.get("--proxy-acme-email"),
            accept_terms: given.has("--proxy-acme-accept-terms"),
            dns_provider: given.get("--proxy-acme-dns-provider"),
            environment_file: given.get("--proxy-acme-env-file"),
        }
    };
    Ok(Some(ProxyConfig {
        bind_addresses: given.list("--proxy-bind"),
        firewall_interfaces: given.list("--proxy-firewall-interface"),
        http_redirect: given
            .switch("--proxy-http-redirect")
            .or_else(|| given.has("--no-proxy-http-redirect").then_some(false)),
        tls,
        vss,
        esplora: vhost(
            "--proxy-esplora-domain",
            "--proxy-esplora-cert",
            "--proxy-esplora-key",
        ),
        rgs: vhost("--proxy-rgs-domain", "--proxy-rgs-cert", "--proxy-rgs-key"),
    }))
}

#[cfg(test)]
mod tests;
