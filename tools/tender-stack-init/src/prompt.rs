//! Spec: specs/deployment-and-bootstrap.md: the questionnaire, over any input and output.

use std::fmt;
use std::io::{self, BufRead, Write};

use crate::detect::{Downgrade, ExistingDeployment, check_fork_downgrade};
use crate::model::*;
use crate::render::render;
use crate::validate::{ValidationError, is_loopback, validate, warnings};

#[derive(Debug)]
pub enum PromptError {
    /// The input ended before the last answer.
    Eof {
        question: String,
    },
    Read {
        question: String,
        source: io::Error,
    },
    Write {
        source: io::Error,
    },
    ForkDowngradeDeclined,
    SummaryDeclined,
    Invalid {
        errors: Vec<ValidationError>,
    },
}

impl fmt::Display for PromptError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Eof { question } => {
                write!(f, "input ended at \"{question}\": nothing written")
            }
            Self::Read { question, source } => {
                write!(f, "cannot read the answer to \"{question}\": {source}")
            }
            Self::Write { source } => write!(f, "cannot write a question: {source}"),
            Self::ForkDowngradeDeclined => {
                f.write_str("the fork downgrade was not confirmed: nothing written")
            }
            Self::SummaryDeclined => f.write_str("not confirmed: nothing written"),
            Self::Invalid { errors } => {
                let errors: Vec<String> = errors.iter().map(ToString::to_string).collect();
                write!(
                    f,
                    "the answers do not make a deployment: {}",
                    errors.join("; ")
                )
            }
        }
    }
}

impl std::error::Error for PromptError {}

type Result<T> = std::result::Result<T, PromptError>;

/// What an unreadable answer should have been.
type Expected = &'static str;

const PROFILES: &str = "\
Profiles:
  1) private-node    an unannounced node
  2) routing-node    a public routing node
  3) wallet-backend  zero-sats server for self-custodial hardware/mobile ldk-node
                     wallets (own Esplora, encrypted VSS, and RGS where available:
                     mainnet and mutinynet by default, optional on signet/regtest,
                     absent on testnet4; no hot keys on the server; pair with
                     manual channels or any LSPS2 LSP)
  4) full-lsp        an LSPS2 provider with the wallet backend
";

/// Comma or space separated; no list entry holds either.
fn list(text: &str) -> Option<Vec<String>> {
    let items: Vec<String> = text
        .split([',', ' ', '\t'])
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    (!items.is_empty()).then_some(items)
}

fn text(value: &str) -> Option<String> {
    (!value.is_empty()).then(|| value.to_owned())
}

fn number<T: std::str::FromStr>(
    value: &str,
    expected: Expected,
) -> std::result::Result<Option<T>, Expected> {
    if value.is_empty() {
        Ok(None)
    } else {
        value.parse().map(Some).map_err(|_| expected)
    }
}

fn reachable(addresses: Option<&[String]>) -> bool {
    addresses.is_some_and(|a| a.iter().any(|a| !is_loopback(a)))
}

fn stack(d: &mut Deployment) -> Option<&mut WalletStack> {
    match &mut d.profile {
        ProfileConfig::PrivateNode(_) | ProfileConfig::RoutingNode(_) => None,
        ProfileConfig::WalletBackend(stack) => Some(stack),
        ProfileConfig::FullLsp(full) => Some(&mut full.stack),
    }
}

fn listener(d: &mut Deployment) -> Option<&mut NodeListener> {
    match &mut d.profile {
        ProfileConfig::PrivateNode(n) => Some(&mut n.listener),
        ProfileConfig::RoutingNode(n) => Some(&mut n.listener),
        ProfileConfig::FullLsp(f) => Some(&mut f.listener),
        ProfileConfig::WalletBackend(_) => None,
    }
}

fn lsps2(d: &mut Deployment) -> Option<&mut Lsps2Config> {
    match &mut d.profile {
        ProfileConfig::FullLsp(f) => Some(&mut f.lsps2),
        _ => None,
    }
}

fn proxy(d: &mut Deployment) -> Option<&mut ProxyConfig> {
    stack(d).and_then(|s| s.proxy.as_mut())
}

fn s3(d: &mut Deployment) -> Option<&mut S3Backup> {
    match stack(d).and_then(|s| s.backup.as_mut()) {
        Some(BackupConfig::S3(s3)) => Some(s3),
        _ => None,
    }
}

fn vhost(p: &mut ProxyConfig, kind: VhostKind) -> Option<&mut VhostConfig> {
    match kind {
        VhostKind::Vss => p.vss.as_mut().map(|v| &mut v.vhost),
        VhostKind::Esplora => p.esplora.as_mut(),
        VhostKind::Rgs => p.rgs.as_mut(),
    }
}

/// The answers a profile starts from, each replaced by its question.
fn draft(kind: ProfileKind) -> Deployment {
    let listener = NodeListener::default();
    let profile = match kind {
        ProfileKind::PrivateNode => ProfileConfig::PrivateNode(PrivateNodeConfig {
            listener,
            peers: Vec::new(),
        }),
        ProfileKind::RoutingNode => ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: String::new(),
            announcement_addresses: None,
            listener,
            peers: Vec::new(),
        }),
        ProfileKind::WalletBackend => ProfileConfig::WalletBackend(WalletStack::default()),
        ProfileKind::FullLsp => ProfileConfig::FullLsp(FullLspConfig {
            alias: None,
            announcement_addresses: None,
            listener,
            lsps2: Lsps2Config::default_preset(),
            stack: WalletStack::default(),
            peers: Vec::new(),
        }),
    };
    Deployment {
        network: Network::Regtest,
        host: HostConfig::default(),
        bitcoind: BitcoindConfig::default(),
        profile,
        metrics: None,
    }
}

/// A group of questions under one `[step/N]` header.
#[derive(Debug, Clone, Copy)]
enum Section {
    Network,
    Host,
    Node,
    Lsps2,
    Services,
    Backups,
    Proxy,
    Advanced,
    Review,
}

impl Section {
    fn title(self) -> &'static str {
        match self {
            Self::Network => "Network",
            Self::Host => "Host",
            Self::Node => "Node",
            Self::Lsps2 => "LSPS2 terms",
            Self::Services => "Wallet services",
            Self::Backups => "Backups",
            Self::Proxy => "TLS proxy",
            Self::Advanced => "Advanced tuning",
            Self::Review => "Review",
        }
    }
}

fn sections(kind: ProfileKind) -> &'static [Section] {
    use Section::*;
    match kind {
        ProfileKind::PrivateNode => &[Network, Host, Advanced, Review],
        ProfileKind::RoutingNode => &[Network, Host, Node, Advanced, Review],
        ProfileKind::WalletBackend => &[Network, Host, Services, Backups, Proxy, Advanced, Review],
        ProfileKind::FullLsp => &[
            Network, Host, Node, Lsps2, Services, Backups, Proxy, Advanced, Review,
        ],
    }
}

/// Whether a group of questions was answered or backed out of.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reply {
    Answered,
    Cancelled,
}

fn cancels(answer: &str) -> bool {
    answer.eq_ignore_ascii_case("cancel")
}

/// `value / 10^places`, without trailing zeros.
fn decimal(value: i64, places: u32) -> String {
    let unit = 10_i64.pow(places);
    let (whole, part) = (value / unit, value % unit);
    let text = format!("{whole}.{part:0width$}", width = places as usize);
    text.trim_end_matches('0').trim_end_matches('.').to_owned()
}

fn percent(ppm: u32) -> String {
    format!("{}%", decimal(ppm.into(), 4))
}

fn sats(msat: i64) -> String {
    format!("{} sat", decimal(msat, 3))
}

/// A question for a secret's file, which `tender-stack.toml` names and never holds.
fn file_question(what: &str) -> String {
    format!(
        "{what} (path on the target host, such as /run/secrets/name, outside /nix/store; it need not exist yet; not the secret)"
    )
}

fn invalid_secret(field: &'static str) -> impl Fn(&ValidationError) -> bool {
    move |e| matches!(e, ValidationError::InvalidSecretPath { field: f, .. } if *f == field)
}

fn invalid_interface(field: &'static str) -> impl Fn(&ValidationError) -> bool {
    move |e| matches!(e, ValidationError::InvalidInterface { field: f, .. } if *f == field)
}

/// A text key of `[backup.s3]`: its question, its refusals and where the answer goes.
type S3Key = (
    &'static str,
    fn(&ValidationError) -> bool,
    fn(&mut S3Backup) -> &mut String,
);

const S3_LOCATION: [S3Key; 3] = [
    (
        "S3 bucket",
        |e| matches!(e, ValidationError::InvalidS3Bucket { .. }),
        |s| &mut s.bucket,
    ),
    (
        "S3 endpoint, host[:port]",
        |e| matches!(e, ValidationError::InvalidS3Endpoint { .. }),
        |s| &mut s.endpoint,
    ),
    (
        "S3 region",
        |e| matches!(e, ValidationError::InvalidS3Region { .. }),
        |s| &mut s.region,
    ),
];

const S3_FILES: [S3Key; 3] = [
    (
        "S3 access key file",
        |e| invalid_secret("backup.s3.key_file")(e),
        |s| &mut s.key_file,
    ),
    (
        "S3 secret key file",
        |e| invalid_secret("backup.s3.secret_key_file")(e),
        |s| &mut s.secret_key_file,
    ),
    (
        "Backup passphrase file",
        |e| invalid_secret("backup.encryption.passphrase_file")(e),
        |s| &mut s.passphrase_file,
    ),
];

struct Prompter<R, W> {
    input: R,
    out: W,
}

impl<R: BufRead, W: Write> Prompter<R, W> {
    fn say(&mut self, line: impl fmt::Display) -> Result<()> {
        writeln!(self.out, "{line}").map_err(|source| PromptError::Write { source })
    }

    fn line(&mut self, question: &str) -> Result<String> {
        write!(self.out, "{question}: ")
            .and_then(|()| self.out.flush())
            .map_err(|source| PromptError::Write { source })?;
        let mut answer = String::new();
        let read = self
            .input
            .read_line(&mut answer)
            .map_err(|source| PromptError::Read {
                question: question.to_owned(),
                source,
            })?;
        if read == 0 {
            return Err(PromptError::Eof {
                question: question.to_owned(),
            });
        }
        Ok(answer.trim().to_owned())
    }

    fn yes(&mut self, question: &str, default: bool) -> Result<bool> {
        let hint = if default { "[Y/n]" } else { "[y/N]" };
        loop {
            match self
                .line(&format!("{question} {hint}"))?
                .to_ascii_lowercase()
                .as_str()
            {
                "" => return Ok(default),
                "y" | "yes" => return Ok(true),
                "n" | "no" => return Ok(false),
                _ => self.say("  answer y or n")?,
            }
        }
    }

    /// Puts `answer` into `d`, unless `set` cannot read it or a rule that `owns` the field refuses it.
    fn accept(
        &mut self,
        answer: &str,
        d: &mut Deployment,
        owns: impl Fn(&ValidationError) -> bool,
        set: impl Fn(&mut Deployment, &str) -> std::result::Result<(), Expected>,
    ) -> Result<bool> {
        let mut next = d.clone();
        if let Err(expected) = set(&mut next, answer) {
            self.say(format_args!("  expected {expected}"))?;
            return Ok(false);
        }
        let errors: Vec<ValidationError> = validate(&next).into_iter().filter(owns).collect();
        for e in &errors {
            self.say(format_args!("  {e}"))?;
        }
        if errors.is_empty() {
            *d = next;
        }
        Ok(errors.is_empty())
    }

    /// Asks until an answer is accepted.
    fn ask(
        &mut self,
        question: &str,
        d: &mut Deployment,
        owns: impl Fn(&ValidationError) -> bool,
        set: impl Fn(&mut Deployment, &str) -> std::result::Result<(), Expected>,
    ) -> Result<()> {
        loop {
            let answer = self.line(question)?;
            if self.accept(&answer, d, &owns, &set)? {
                return Ok(());
            }
        }
    }

    /// As `ask`, but `cancel` backs out.
    fn ask_or_cancel(
        &mut self,
        question: &str,
        d: &mut Deployment,
        owns: impl Fn(&ValidationError) -> bool,
        set: impl Fn(&mut Deployment, &str) -> std::result::Result<(), Expected>,
    ) -> Result<Reply> {
        loop {
            let answer = self.line(question)?;
            if cancels(&answer) {
                return Ok(Reply::Cancelled);
            }
            if self.accept(&answer, d, &owns, &set)? {
                return Ok(Reply::Answered);
            }
        }
    }

    fn profile(&mut self) -> Result<ProfileKind> {
        write!(self.out, "{PROFILES}").map_err(|source| PromptError::Write { source })?;
        loop {
            let answer = self.line("Profile (number or name)")?;
            let numbered = answer
                .parse::<usize>()
                .ok()
                .and_then(|n| ProfileKind::ALL.get(n.checked_sub(1)?).copied());
            match numbered.or_else(|| ProfileKind::parse_ignoring_case(&answer)) {
                Some(kind) => return Ok(kind),
                None => self.say("  expected 1 to 4 or a profile name")?,
            }
        }
    }

    fn network(&mut self, d: &mut Deployment) -> Result<()> {
        let question = if d.profile.kind() == ProfileKind::WalletBackend {
            "Network (mainnet, mutinynet, testnet4, signet, regtest) [mutinynet]"
        } else {
            "Network (mutinynet, testnet4, signet, regtest) [mutinynet]"
        };
        self.ask(
            question,
            d,
            |e| matches!(e, ValidationError::MainnetUnsupported { .. }),
            |d, a| {
                d.network = match a {
                    "" => Network::Mutinynet,
                    _ => Network::parse_ignoring_case(a).ok_or("a network name")?,
                };
                Ok(())
            },
        )
    }

    fn host(&mut self, d: &mut Deployment) -> Result<()> {
        self.ask(
            "Host name (blank to leave unset)",
            d,
            |e| matches!(e, ValidationError::InvalidHostname { .. }),
            |d, a| {
                d.host.hostname = text(a);
                Ok(())
            },
        )
    }

    fn bitcoind(&mut self, d: &mut Deployment) -> Result<()> {
        d.bitcoind.txindex = self.yes("Keep a transaction index", false)?.then_some(true);
        self.ask(
            "bitcoind database cache in MiB (blank for the default)",
            d,
            |e| matches!(e, ValidationError::InvalidDbCache { .. }),
            |d, a| {
                d.bitcoind.db_cache = number(a, "a number of MiB")?;
                Ok(())
            },
        )?;
        if !self.yes("Accept inbound Bitcoin P2P connections", false)? {
            return Ok(());
        }
        d.bitcoind.p2p = Some(BitcoindP2pConfig {
            listen: Some(true),
            ..BitcoindP2pConfig::default()
        });
        self.ask(
            "P2P port (blank for the network's)",
            d,
            |e| matches!(e, ValidationError::InvalidP2pPort { .. }),
            |d, a| {
                if let Some(p2p) = &mut d.bitcoind.p2p {
                    p2p.port = number(a, "a port")?;
                }
                Ok(())
            },
        )?;
        self.ask(
            "P2P bind addresses, comma or space separated (blank for every interface)",
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::InvalidIp {
                        field: "bitcoind.p2p.bind",
                        ..
                    }
                )
            },
            |d, a| {
                if let Some(p2p) = &mut d.bitcoind.p2p {
                    p2p.bind = list(a);
                }
                Ok(())
            },
        )?;
        let bind = d.bitcoind.p2p.as_ref().and_then(|p| p.bind.as_deref());
        if bind.is_none() {
            self.say(
                "  warning: listen = true without bind: Bitcoin Core listens on every interface",
            )?;
        }
        if bind.is_none() || reachable(bind) {
            self.ask(
                "Interfaces to open the P2P port on, such as eth0 or enp1s0, comma or space separated (blank for none)",
                d,
                invalid_interface("bitcoind.p2p.firewall_interfaces"),
                |d, a| {
                    if let Some(p2p) = &mut d.bitcoind.p2p {
                        p2p.firewall_interfaces = list(a);
                    }
                    Ok(())
                },
            )?;
        }
        Ok(())
    }

    fn alias(&mut self, d: &mut Deployment) -> Result<()> {
        let question = if d.profile.kind() == ProfileKind::RoutingNode {
            "Node alias"
        } else {
            self.say(
                "Without an alias the node stays unannounced, and the channels it opens meanwhile stay private for good: BOLT #2 fixes that when a channel opens, so it cannot be announced later.",
            )?;
            "Node alias (blank to stay unannounced)"
        };
        self.ask(
            question,
            d,
            |e| matches!(e, ValidationError::InvalidAlias { .. }),
            |d, a| {
                match &mut d.profile {
                    ProfileConfig::RoutingNode(n) => a.clone_into(&mut n.alias),
                    ProfileConfig::FullLsp(f) => f.alias = text(a),
                    _ => {}
                }
                Ok(())
            },
        )
    }

    fn announcements(&mut self, d: &mut Deployment) -> Result<()> {
        let announces = match &d.profile {
            ProfileConfig::RoutingNode(_) => true,
            ProfileConfig::FullLsp(f) => f.alias.is_some(),
            ProfileConfig::PrivateNode(_) | ProfileConfig::WalletBackend(_) => false,
        };
        if !announces {
            return Ok(());
        }
        let example = d
            .network
            .node_p2p_port()
            .map(|port| format!(" such as node.example.com:{port}"))
            .unwrap_or_default();
        self.ask(
            &format!(
                "Announcement addresses, host:port{example}, comma or space separated (blank for none)"
            ),
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::InvalidSocketAddress { .. }
                        | ValidationError::TooManyDnsAnnouncements { .. }
                )
            },
            |d, a| {
                match &mut d.profile {
                    ProfileConfig::RoutingNode(n) => n.announcement_addresses = list(a),
                    ProfileConfig::FullLsp(f) => f.announcement_addresses = list(a),
                    _ => {}
                }
                Ok(())
            },
        )
    }

    fn node_listener(&mut self, d: &mut Deployment) -> Result<()> {
        if listener(d).is_none() {
            return Ok(());
        }
        self.announcements(d)?;
        self.ask(
            "Node listen address (blank for loopback)",
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::InvalidIp {
                        field: "node.bind_address",
                        ..
                    }
                )
            },
            |d, a| {
                if let Some(l) = listener(d) {
                    l.bind_address = text(a);
                }
                Ok(())
            },
        )?;
        if listener(d).is_some_and(|l| l.bind_address.as_deref().is_some_and(|a| !is_loopback(a))) {
            self.ask(
                "Interfaces to open the node's port on, such as eth0 or enp1s0, comma or space separated (blank for none)",
                d,
                invalid_interface("node.firewall_interfaces"),
                |d, a| {
                    if let Some(l) = listener(d) {
                        l.firewall_interfaces = list(a);
                    }
                    Ok(())
                },
            )?;
        }
        self.ask(
            "Node log level (Off, Error, Warn, Info, Debug, Trace; blank for the default)",
            d,
            |_| false,
            |d, a| {
                let level = match a {
                    "" => None,
                    _ => Some(LogLevel::parse_ignoring_case(a).ok_or("a log level")?),
                };
                if let Some(l) = listener(d) {
                    l.log_level = level;
                }
                Ok(())
            },
        )
    }

    /// The keys a first deployment can leave at their defaults.
    fn tuning(&mut self, d: &mut Deployment) -> Result<()> {
        if !self.yes("Customize advanced host/network tuning", false)? {
            return Ok(());
        }
        d.host.hardened = self.yes("Harden the host", true)?;
        self.bitcoind(d)?;
        self.node_listener(d)?;
        if proxy(d).is_some_and(|p| reachable(p.bind_addresses.as_deref())) {
            self.ask(
                "Interfaces to open the proxy's ports on, such as eth0 or enp1s0, comma or space separated (blank for none)",
                d,
                invalid_interface("proxy.firewall_interfaces"),
                |d, a| {
                    if let Some(p) = proxy(d) {
                        p.firewall_interfaces = list(a);
                    }
                    Ok(())
                },
            )?;
        }
        if proxy(d).is_some_and(|p| p.vss.is_some()) {
            self.ask(
                "Largest VSS request body in bytes (blank for 16777216, 16 MiB)",
                d,
                |e| matches!(e, ValidationError::InvalidMaxRequestBodySize { .. }),
                |d, a| {
                    let size = number(a, "a number of bytes")?;
                    if let Some(v) = proxy(d).and_then(|p| p.vss.as_mut()) {
                        v.max_request_body_size = size;
                    }
                    Ok(())
                },
            )?;
        }
        Ok(())
    }

    fn lsps2(&mut self, d: &mut Deployment) -> Result<()> {
        let preset = Lsps2Config::default_preset();
        self.say(format_args!(
            "Default LSPS2 terms: opening fee {} ppm ({}), at least {} msat ({}); payments {} msat ({}) to {} msat ({}); over-provisioning {} ppm ({})",
            preset.opening_fee_ppm,
            percent(preset.opening_fee_ppm),
            preset.min_opening_fee_msat,
            sats(preset.min_opening_fee_msat),
            preset.min_payment_size_msat,
            sats(preset.min_payment_size_msat),
            preset.max_payment_size_msat,
            sats(preset.max_payment_size_msat),
            preset.over_provisioning_ppm,
            percent(preset.over_provisioning_ppm),
        ))?;
        if !self.yes("Use the default terms", true)? {
            self.terms(d)?;
        }
        // An unannounced node has no gossip to advertise in.
        if matches!(&d.profile, ProfileConfig::FullLsp(f) if f.alias.is_some()) {
            let advertise = self.yes("Advertise the LSPS2 service in gossip", false)?;
            if let Some(l) = lsps2(d) {
                l.advertise_service = advertise;
            }
        }
        if self.yes("Set advanced LSPS2 terms", false)? {
            self.advanced(d)?;
        }
        Ok(())
    }

    /// A blank answer keeps what `d` holds, which is the preset shown.
    fn term<T: std::str::FromStr + Copy + 'static>(
        &mut self,
        question: &str,
        d: &mut Deployment,
        owns: impl Fn(&ValidationError) -> bool,
        set: fn(&mut Lsps2Config, T),
    ) -> Result<()> {
        self.ask(question, d, owns, |d, a| {
            if let Some(value) = number(a, "a number")?
                && let Some(l) = lsps2(d)
            {
                set(l, value);
            }
            Ok(())
        })
    }

    fn terms(&mut self, d: &mut Deployment) -> Result<()> {
        let preset = Lsps2Config::default_preset();
        let negative = |field: &'static str| move |e: &ValidationError| matches!(e, ValidationError::InvalidMsat { field: f, .. } if *f == field);
        self.term(
            &format!(
                "Opening fee in ppm [{}, {}]",
                preset.opening_fee_ppm,
                percent(preset.opening_fee_ppm)
            ),
            d,
            |_| false,
            |l, v| {
                l.opening_fee_ppm = v;
            },
        )?;
        self.term(
            &format!(
                "Minimum opening fee in msat [{}, {}]",
                preset.min_opening_fee_msat,
                sats(preset.min_opening_fee_msat)
            ),
            d,
            negative("lsps2.min_opening_fee_msat"),
            |l, v| l.min_opening_fee_msat = v,
        )?;
        self.term(
            &format!(
                "Minimum payment size in msat [{}, {}]",
                preset.min_payment_size_msat,
                sats(preset.min_payment_size_msat)
            ),
            d,
            negative("lsps2.min_payment_size_msat"),
            |l, v| l.min_payment_size_msat = v,
        )?;
        self.term(
            &format!(
                "Maximum payment size in msat [{}, {}]",
                preset.max_payment_size_msat,
                sats(preset.max_payment_size_msat)
            ),
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::InvalidMsat {
                        field: "lsps2.max_payment_size_msat",
                        ..
                    } | ValidationError::Lsps2PaymentBounds { .. }
                )
            },
            |l, v| l.max_payment_size_msat = v,
        )?;
        self.term(
            &format!(
                "Over-provisioning in ppm [{}, {}]",
                preset.over_provisioning_ppm,
                percent(preset.over_provisioning_ppm)
            ),
            d,
            |_| false,
            |l, v| {
                l.over_provisioning_ppm = v;
            },
        )
    }

    fn optional_u32(
        &mut self,
        question: &str,
        d: &mut Deployment,
        set: fn(&mut Lsps2Config, Option<u32>),
    ) -> Result<()> {
        self.ask(
            question,
            d,
            |_| false,
            |d, a| {
                let value = number(a, "a number")?;
                if let Some(l) = lsps2(d) {
                    set(l, value);
                }
                Ok(())
            },
        )
    }

    fn advanced(&mut self, d: &mut Deployment) -> Result<()> {
        self.optional_u32(
            "Minimum channel lifetime in blocks (blank for the default)",
            d,
            |l, v| l.min_channel_lifetime = v,
        )?;
        self.optional_u32(
            "Maximum client to_self_delay in blocks (blank for the default)",
            d,
            |l, v| l.max_client_to_self_delay = v,
        )?;
        self.ask(
            "Existing client buys (open, splice_or_fail, splice_or_open; blank for the default)",
            d,
            |_| false,
            |d, a| {
                let value = match a {
                    "" => None,
                    _ => Some(
                        ExistingClientBuys::parse_ignoring_case(a)
                            .ok_or("open, splice_or_fail or splice_or_open")?,
                    ),
                };
                if let Some(l) = lsps2(d) {
                    l.existing_client_buys = value;
                }
                Ok(())
            },
        )?;
        let trust_allowed = lsps2(d).is_some_and(|l| {
            matches!(
                l.existing_client_buys,
                Some(ExistingClientBuys::Open | ExistingClientBuys::SpliceOrOpen)
            )
        });
        let trusts = trust_allowed && self.yes("Let the client trust the LSP", false)?;
        let keep_reserve = self.yes("Keep the client's channel reserve", false)?;
        if let Some(l) = lsps2(d) {
            l.client_trusts_lsp = trusts.then_some(true);
            l.disable_client_reserve = keep_reserve.then_some(false);
        }
        self.optional_u32(
            "Inbound splice minimum depth in confirmations (blank for the default)",
            d,
            |l, v| l.inbound_splice_min_depth = v,
        )
    }

    fn services(&mut self, d: &mut Deployment) -> Result<()> {
        let fulcrum = self.yes("Run Fulcrum, an Electrum server", false)?;
        if let Some(s) = stack(d) {
            s.wallet.fulcrum_enable = fulcrum;
        }
        self.rgs(d)
    }

    fn rgs(&mut self, d: &mut Deployment) -> Result<()> {
        let network = d.network;
        if network == Network::Testnet4 {
            return Ok(());
        }
        let by_default = matches!(network, Network::Mainnet | Network::Mutinynet);
        let on = self.yes("Run Rapid Gossip Sync", by_default)?;
        if let Some(s) = stack(d) {
            s.wallet.rgs_enable = (on != by_default).then_some(on);
        }
        if !on {
            return Ok(());
        }
        let question = if by_default {
            "RGS peers, pubkey@host:port, comma or space separated (blank for the public ones)"
        } else {
            "RGS peers, pubkey@host:port, comma or space separated (blank to turn RGS back off)"
        };
        loop {
            let answer = self.line(question)?;
            if !by_default && (answer.is_empty() || cancels(&answer)) {
                if let Some(s) = stack(d) {
                    s.wallet.rgs_enable = None;
                }
                return self.say("  RGS left off");
            }
            let accepted = self.accept(
                &answer,
                d,
                |e| {
                    matches!(
                        e,
                        ValidationError::InvalidRgsPeer { .. }
                            | ValidationError::RgsPeersRequiredOnNetwork { .. }
                    )
                },
                |d, a| {
                    if let Some(s) = stack(d) {
                        s.wallet.rgs_peers = list(a);
                    }
                    Ok(())
                },
            )?;
            if accepted {
                return Ok(());
            }
        }
    }

    fn backups(&mut self, d: &mut Deployment) -> Result<()> {
        self.say(
            "Backups cover the VSS and RGS PostgreSQL databases only, never keys_mnemonic or Lightning channel state.",
        )?;
        let required = d.network == Network::Mainnet;
        let question = if required {
            "Database backups (required on mainnet): posix, s3, or none (disposable setups only)"
        } else {
            "Database backups: none, posix or s3 [none]"
        };
        loop {
            let answer = self.line(question)?;
            match answer.to_ascii_lowercase().as_str() {
                "" if !required => return Ok(()),
                "" => self.say(
                    "  backups are required on mainnet: choose posix, s3, or type none for a disposable setup",
                )?,
                "none" if !required => return Ok(()),
                "none" => {
                    self.say(
                        "  losing a mainnet VSS database loses every client's encrypted Lightning state.",
                    )?;
                    if self.yes(
                        "Continue without backups for a disposable test setup",
                        false,
                    )? {
                        if let Some(s) = stack(d) {
                            s.backup = Some(BackupConfig::AcknowledgedNone);
                        }
                        return Ok(());
                    }
                }
                "posix" => return self.posix(d),
                "s3" => {
                    if self.s3(d)? == Reply::Answered {
                        return Ok(());
                    }
                    if let Some(s) = stack(d) {
                        s.backup = None;
                    }
                }
                _ => self.say("  expected none, posix or s3")?,
            }
        }
    }

    fn posix(&mut self, d: &mut Deployment) -> Result<()> {
        if let Some(s) = stack(d) {
            s.backup = Some(BackupConfig::Posix {
                directory: String::new(),
                encryption_passphrase_file: None,
            });
        }
        self.ask(
            "Backup directory, ideally on another disk",
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::InvalidDirectoryPath { .. }
                        | ValidationError::BackupDirForbidden { .. }
                )
            },
            |d, a| {
                if let Some(BackupConfig::Posix { directory, .. }) =
                    stack(d).and_then(|s| s.backup.as_mut())
                {
                    a.clone_into(directory);
                }
                Ok(())
            },
        )?;
        if !self.yes("Encrypt the backups", false)? {
            return Ok(());
        }
        self.ask(
            &file_question("Passphrase file"),
            d,
            invalid_secret("backup.encryption.passphrase_file"),
            |d, a| {
                if let Some(BackupConfig::Posix {
                    encryption_passphrase_file,
                    ..
                }) = stack(d).and_then(|s| s.backup.as_mut())
                {
                    *encryption_passphrase_file = Some(a.to_owned());
                }
                Ok(())
            },
        )
    }

    fn s3_key(&mut self, question: &str, d: &mut Deployment, key: S3Key) -> Result<Reply> {
        let (_, owns, field) = key;
        self.ask_or_cancel(question, d, owns, |d, a| {
            if let Some(s) = s3(d) {
                a.clone_into(field(s));
            }
            Ok(())
        })
    }

    fn s3(&mut self, d: &mut Deployment) -> Result<Reply> {
        self.say(
            "S3 backups are always encrypted and need three files on the target host: the access key, the secret key and the passphrase. Answer `cancel` to any S3 question to go back.",
        )?;
        if let Some(s) = stack(d) {
            s.backup = Some(BackupConfig::S3(S3Backup {
                passphrase_file: String::new(),
                bucket: String::new(),
                endpoint: String::new(),
                region: String::new(),
                key_file: String::new(),
                secret_key_file: String::new(),
                // Path style conflicts with no bucket or endpoint.
                uri_style: S3UriStyle::Path,
                path_prefix: String::new(),
            }));
        }
        for key in S3_LOCATION {
            if self.s3_key(key.0, d, key)? == Reply::Cancelled {
                return Ok(Reply::Cancelled);
            }
        }
        let mut host_style = d.clone();
        if let Some(s) = s3(&mut host_style) {
            s.uri_style = S3UriStyle::Host;
        }
        let default = if validate(&host_style)
            .iter()
            .any(|e| matches!(e, ValidationError::S3HostStyleConflict { .. }))
        {
            S3UriStyle::Path
        } else {
            S3UriStyle::Host
        };
        let style = self.ask_or_cancel(
            &format!("S3 URI style, host or path [{default}]"),
            d,
            |e| matches!(e, ValidationError::S3HostStyleConflict { .. }),
            |d, a| {
                let style = match a {
                    "" => default,
                    _ => S3UriStyle::parse_ignoring_case(a).ok_or("host or path")?,
                };
                if let Some(s) = s3(d) {
                    s.uri_style = style;
                }
                Ok(())
            },
        )?;
        if style == Reply::Cancelled {
            return Ok(Reply::Cancelled);
        }
        let prefix: S3Key = (
            "Path prefix in the bucket, such as /my-node",
            |e| matches!(e, ValidationError::InvalidS3PathPrefix { .. }),
            |s| &mut s.path_prefix,
        );
        if self.s3_key(prefix.0, d, prefix)? == Reply::Cancelled {
            return Ok(Reply::Cancelled);
        }
        for key in S3_FILES {
            if self.s3_key(&file_question(key.0), d, key)? == Reply::Cancelled {
                return Ok(Reply::Cancelled);
            }
        }
        Ok(Reply::Answered)
    }

    fn proxy(&mut self, d: &mut Deployment) -> Result<()> {
        self.say("Without the TLS proxy, the services stay on loopback.")?;
        if !self.yes("Run a TLS proxy", false)? {
            return Ok(());
        }
        if let Some(s) = stack(d) {
            s.proxy = Some(ProxyConfig {
                bind_addresses: None,
                firewall_interfaces: None,
                http_redirect: None,
                tls: ProxyTls::Manual,
                vss: None,
                esplora: None,
                rgs: None,
            });
        }
        if self.proxy_questions(d)? == Reply::Cancelled {
            if let Some(s) = stack(d) {
                s.proxy = None;
            }
            self.say("  no TLS proxy")?;
        }
        Ok(())
    }

    /// TLS first: ACME refuses domains that manual certificates allow.
    fn proxy_questions(&mut self, d: &mut Deployment) -> Result<Reply> {
        if self.tls(d)? == Reply::Cancelled || self.vhosts(d)? == Reply::Cancelled {
            return Ok(Reply::Cancelled);
        }
        if proxy(d).is_some_and(|p| p.tls == ProxyTls::Manual) {
            self.certificates(d)?;
        }
        self.proxy_listener(d)
    }

    fn domain(&mut self, d: &mut Deployment, kind: VhostKind, field: &'static str) -> Result<()> {
        self.ask(
            &format!("Domain of the {kind} service (blank to not proxy it)"),
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::InvalidDnsHostname { field: f, .. }
                    | ValidationError::AcmeDomainSingleLabel { field: f, .. } if *f == field
                ) || matches!(e, ValidationError::ProxyDuplicateDomain { .. })
            },
            |d, a| {
                let vhost = text(a).map(|domain| VhostConfig {
                    domain,
                    ssl_certificate: None,
                    ssl_certificate_key: None,
                });
                if let Some(p) = proxy(d) {
                    match kind {
                        VhostKind::Vss => {
                            p.vss = vhost.map(|vhost| VssVhostConfig {
                                vhost,
                                max_request_body_size: None,
                            });
                        }
                        VhostKind::Esplora => p.esplora = vhost,
                        VhostKind::Rgs => p.rgs = vhost,
                    }
                }
                Ok(())
            },
        )
    }

    fn vhosts(&mut self, d: &mut Deployment) -> Result<Reply> {
        loop {
            self.domain(d, VhostKind::Vss, "proxy.vss.domain")?;
            self.domain(d, VhostKind::Esplora, "proxy.esplora.domain")?;
            let network = d.network;
            if stack(d).is_some_and(|s| s.wallet.rgs_on(network)) {
                self.domain(d, VhostKind::Rgs, "proxy.rgs.domain")?;
            }
            if proxy(d).is_some_and(|p| p.vhosts().next().is_some()) {
                return Ok(Reply::Answered);
            }
            if self.yes("No domain given: run without the TLS proxy", true)? {
                return Ok(Reply::Cancelled);
            }
        }
    }

    fn tls(&mut self, d: &mut Deployment) -> Result<Reply> {
        let mut email = None;
        loop {
            let answer = self.line(
                "TLS certificates: acme, manual, or cancel to run without the proxy [acme]",
            )?;
            match answer.to_ascii_lowercase().as_str() {
                "" | "acme" => {
                    if self.acme(d, &mut email)? {
                        return Ok(Reply::Answered);
                    }
                }
                "manual" => {
                    if let Some(p) = proxy(d) {
                        p.tls = ProxyTls::Manual;
                    }
                    return Ok(Reply::Answered);
                }
                "cancel" => return Ok(Reply::Cancelled),
                _ => self.say("  expected acme, manual or cancel")?,
            }
        }
    }

    /// False when the certificate authority's terms are declined; `email` outlives that.
    fn acme(&mut self, d: &mut Deployment, email: &mut Option<String>) -> Result<bool> {
        if let Some(p) = proxy(d) {
            p.tls = ProxyTls::Acme {
                email: email.clone(),
                accept_terms: false,
                dns_provider: None,
                environment_file: None,
            };
        }
        let question = match email {
            Some(email) => format!("ACME account email [{email}]"),
            None => "ACME account email".to_owned(),
        };
        self.ask(
            &question,
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::ProxyAcmeEmailRequired
                        | ValidationError::InvalidAcmeEmail { .. }
                        | ValidationError::InvalidNonEmptyStr {
                            field: "proxy.acme.email"
                        }
                )
            },
            |d, a| {
                if let Some(ProxyTls::Acme { email, .. }) = proxy(d).map(|p| &mut p.tls)
                    && !a.is_empty()
                {
                    *email = Some(a.to_owned());
                }
                Ok(())
            },
        )?;
        if let Some(ProxyTls::Acme { email: given, .. }) = proxy(d).map(|p| &mut p.tls) {
            email.clone_from(given);
        }
        if !self.yes("Accept the certificate authority's terms of service", false)? {
            self.say("  ACME needs the terms accepted")?;
            return Ok(false);
        }
        if let Some(ProxyTls::Acme { accept_terms, .. }) = proxy(d).map(|p| &mut p.tls) {
            *accept_terms = true;
        }
        self.dns01(d)?;
        Ok(true)
    }

    fn dns01(&mut self, d: &mut Deployment) -> Result<()> {
        self.ask(
            "DNS-01 provider, a lego code such as cloudflare, route53 or rfc2136 (blank for HTTP-01)",
            d,
            |e| matches!(e, ValidationError::InvalidDnsProvider { .. }),
            |d, a| {
                if let Some(ProxyTls::Acme { dns_provider, .. }) = proxy(d).map(|p| &mut p.tls) {
                    *dns_provider = text(a);
                }
                Ok(())
            },
        )?;
        let provided = proxy(d).is_some_and(|p| {
            matches!(
                p.tls,
                ProxyTls::Acme {
                    dns_provider: Some(_),
                    ..
                }
            )
        });
        if !provided {
            return Ok(());
        }
        self.ask(
            "File of the DNS provider's lego settings, as KEY=VALUE lines (path on the target host outside /nix/store; it need not exist yet; blank for none)",
            d,
            invalid_secret("proxy.acme.environment_file"),
            |d, a| {
                if let Some(ProxyTls::Acme {
                    environment_file, ..
                }) = proxy(d).map(|p| &mut p.tls)
                {
                    *environment_file = text(a);
                }
                Ok(())
            },
        )
    }

    fn certificates(&mut self, d: &mut Deployment) -> Result<()> {
        let kinds: Vec<VhostKind> = proxy(d)
            .map(|p| p.vhosts().map(|(k, _)| k).collect())
            .unwrap_or_default();
        for kind in kinds {
            let (certificate, key) = match kind {
                VhostKind::Vss => ("proxy.vss.ssl_certificate", "proxy.vss.ssl_certificate_key"),
                VhostKind::Esplora => (
                    "proxy.esplora.ssl_certificate",
                    "proxy.esplora.ssl_certificate_key",
                ),
                VhostKind::Rgs => ("proxy.rgs.ssl_certificate", "proxy.rgs.ssl_certificate_key"),
            };
            self.ask(
                &file_question(&format!("Certificate of the {kind} domain")),
                d,
                invalid_secret(certificate),
                |d, a| {
                    if let Some(v) = proxy(d).and_then(|p| vhost(p, kind)) {
                        v.ssl_certificate = Some(a.to_owned());
                    }
                    Ok(())
                },
            )?;
            self.ask(
                &file_question(&format!("Certificate key of the {kind} domain")),
                d,
                invalid_secret(key),
                |d, a| {
                    if let Some(v) = proxy(d).and_then(|p| vhost(p, kind)) {
                        v.ssl_certificate_key = Some(a.to_owned());
                    }
                    Ok(())
                },
            )?;
        }
        Ok(())
    }

    fn proxy_listener(&mut self, d: &mut Deployment) -> Result<Reply> {
        let http01 = loop {
            let http01 = proxy(d).is_some_and(|p| {
                matches!(
                    p.tls,
                    ProxyTls::Acme {
                        dns_provider: None,
                        ..
                    }
                )
            });
            let question = if http01 {
                "Proxy listen addresses, comma or space separated; HTTP-01 needs one beyond loopback (`dns` for DNS-01, `cancel` to run without the proxy) [0.0.0.0]"
            } else {
                "Proxy listen addresses, comma or space separated (blank for loopback)"
            };
            let mut answer = self.line(question)?;
            if cancels(&answer) {
                return Ok(Reply::Cancelled);
            }
            if http01 && answer.eq_ignore_ascii_case("dns") {
                self.dns01(d)?;
                continue;
            }
            if http01 && answer.is_empty() {
                "0.0.0.0".clone_into(&mut answer);
            }
            let accepted = self.accept(
                &answer,
                d,
                |e| {
                    matches!(
                        e,
                        ValidationError::InvalidIp {
                            field: "proxy.bind_addresses",
                            ..
                        } | ValidationError::ProxyHttp01RequiresNonLoopback
                    )
                },
                |d, a| {
                    if let Some(p) = proxy(d) {
                        p.bind_addresses = list(a);
                    }
                    Ok(())
                },
            )?;
            if accepted {
                break http01;
            }
        };
        if !http01
            && !self.yes("Redirect HTTP to HTTPS", true)?
            && let Some(p) = proxy(d)
        {
            p.http_redirect = Some(false);
        }
        Ok(Reply::Answered)
    }
}

/// Asks for a deployment that replaces `existing`, and returns it once confirmed.
/// The second value is `Allow` when the operator was asked about a fork downgrade and agreed.
pub fn questionnaire(
    input: impl BufRead,
    out: impl Write,
    existing: Option<&ExistingDeployment>,
    downgrade: Downgrade,
) -> Result<(Deployment, Downgrade)> {
    let mut p = Prompter { input, out };
    let mut d = draft(p.profile()?);
    let mut downgrade = downgrade;
    let sections = sections(d.profile.kind());
    for (index, section) in sections.iter().enumerate() {
        p.say(format_args!(
            "\n[{}/{}] {}",
            index + 1,
            sections.len(),
            section.title()
        ))?;
        match section {
            Section::Network => {
                p.network(&mut d)?;
                if downgrade == Downgrade::Refuse
                    && let Some(existing) = existing
                    && let Err(risk) = check_fork_downgrade(existing, d.profile.kind(), d.network)
                {
                    p.say(format_args!("warning: {risk}"))?;
                    p.say(
                        "Continue only for a fresh host, or after exporting the seed, closing all channels, confirming no pending closure balances remain, sweeping on-chain funds, stopping ldk-server, and moving /var/lib/ldk-server-<network> aside (moving it with open channels can lose funds, and upstream's ldk-server refuses to start on existing fork state).",
                    )?;
                    if p.line("Type `downgrade` to continue")? != "downgrade" {
                        return Err(PromptError::ForkDowngradeDeclined);
                    }
                    downgrade = Downgrade::Allow;
                }
            }
            Section::Host => p.host(&mut d)?,
            Section::Node => p.alias(&mut d)?,
            Section::Lsps2 => p.lsps2(&mut d)?,
            Section::Services => p.services(&mut d)?,
            Section::Backups => p.backups(&mut d)?,
            Section::Proxy => p.proxy(&mut d)?,
            Section::Advanced => p.tuning(&mut d)?,
            Section::Review => {
                let errors = validate(&d);
                if !errors.is_empty() {
                    return Err(PromptError::Invalid { errors });
                }
                p.say(render(&d))?;
                for w in warnings(&d) {
                    p.say(format_args!("warning: {w}"))?;
                }
                if !p.yes("Write this deployment", true)? {
                    return Err(PromptError::SummaryDeclined);
                }
            }
        }
    }
    Ok((d, downgrade))
}

#[cfg(test)]
mod tests;
