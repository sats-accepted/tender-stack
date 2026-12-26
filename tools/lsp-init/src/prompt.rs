//! Spec 11: the questionnaire, over any input and output.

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
        ProfileKind::PrivateNode => ProfileConfig::PrivateNode(PrivateNodeConfig { listener }),
        ProfileKind::RoutingNode => ProfileConfig::RoutingNode(RoutingNodeConfig {
            alias: String::new(),
            announcement_addresses: None,
            listener,
        }),
        ProfileKind::WalletBackend => ProfileConfig::WalletBackend(WalletStack::default()),
        ProfileKind::FullLsp => ProfileConfig::FullLsp(FullLspConfig {
            alias: None,
            announcement_addresses: None,
            listener,
            lsps2: Lsps2Config::default_preset(),
            stack: WalletStack::default(),
        }),
    };
    Deployment {
        network: Network::Regtest,
        host: HostConfig::default(),
        bitcoind: BitcoindConfig::default(),
        profile,
    }
}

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

    /// Asks until `set` reads the answer and no rule that `owns` the field refuses it.
    fn ask(
        &mut self,
        question: &str,
        d: &mut Deployment,
        owns: impl Fn(&ValidationError) -> bool,
        set: impl Fn(&mut Deployment, &str) -> std::result::Result<(), Expected>,
    ) -> Result<()> {
        loop {
            let answer = self.line(question)?;
            let mut next = d.clone();
            if let Err(expected) = set(&mut next, &answer) {
                self.say(format_args!("  expected {expected}"))?;
                continue;
            }
            let errors: Vec<ValidationError> = validate(&next).into_iter().filter(&owns).collect();
            if errors.is_empty() {
                *d = next;
                return Ok(());
            }
            for e in errors {
                self.say(format_args!("  {e}"))?;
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
            match numbered.or_else(|| ProfileKind::parse(&answer)) {
                Some(kind) => return Ok(kind),
                None => self.say("  expected 1 to 4 or a profile name")?,
            }
        }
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
        )?;
        d.host.hardened = self.yes("Harden the host", true)?;
        Ok(())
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
            |_| false,
            |d, a| {
                if let Some(p2p) = &mut d.bitcoind.p2p {
                    p2p.port = number(a, "a port")?;
                }
                Ok(())
            },
        )?;
        self.ask(
            "P2P bind addresses (blank for every interface)",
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
            let answer = self.line("Interfaces to open the P2P port on (blank for none)")?;
            if let Some(p2p) = &mut d.bitcoind.p2p {
                p2p.firewall_interfaces = list(&answer);
            }
        }
        Ok(())
    }

    fn node(&mut self, d: &mut Deployment) -> Result<()> {
        let kind = d.profile.kind();
        if kind == ProfileKind::WalletBackend {
            return Ok(());
        }
        if kind != ProfileKind::PrivateNode {
            self.announcement(d)?;
        }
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
        if let Some(l) = listener(d)
            && l.bind_address.as_deref().is_some_and(|a| !is_loopback(a))
        {
            l.firewall_interfaces =
                list(&self.line("Interfaces to open the node's port on (blank for none)")?);
        }
        self.ask(
            "Node log level (Off, Error, Warn, Info, Debug, Trace; blank for the default)",
            d,
            |_| false,
            |d, a| {
                let level = match a {
                    "" => None,
                    _ => Some(LogLevel::parse(a).ok_or("a log level")?),
                };
                if let Some(l) = listener(d) {
                    l.log_level = level;
                }
                Ok(())
            },
        )
    }

    fn announcement(&mut self, d: &mut Deployment) -> Result<()> {
        let required = d.profile.kind() == ProfileKind::RoutingNode;
        let question = if required {
            "Node alias"
        } else {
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
        )?;
        if let ProfileConfig::FullLsp(f) = &d.profile
            && f.alias.is_none()
        {
            return Ok(());
        }
        self.ask(
            "Announcement addresses, host:port (blank for none)",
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

    fn lsps2(&mut self, d: &mut Deployment) -> Result<()> {
        if d.profile.kind() != ProfileKind::FullLsp {
            return Ok(());
        }
        let preset = Lsps2Config::default_preset();
        self.say(format_args!(
            "Default LSPS2 terms: opening fee {} ppm, at least {} msat; payments {} to {} msat; over-provisioning {} ppm",
            preset.opening_fee_ppm,
            preset.min_opening_fee_msat,
            preset.min_payment_size_msat,
            preset.max_payment_size_msat,
            preset.over_provisioning_ppm,
        ))?;
        if !self.yes("Use the default terms", true)? {
            self.terms(d)?;
        }
        let advertise = self.yes("Advertise the LSPS2 service in gossip", false)?;
        if let Some(l) = lsps2(d) {
            l.advertise_service = advertise;
        }
        if self.yes("Set advanced LSPS2 terms", false)? {
            self.advanced(d)?;
        }
        Ok(())
    }

    fn term<T: std::str::FromStr + Copy + 'static>(
        &mut self,
        question: &str,
        d: &mut Deployment,
        owns: impl Fn(&ValidationError) -> bool,
        set: fn(&mut Lsps2Config, T),
    ) -> Result<()> {
        self.ask(question, d, owns, |d, a| {
            let value = number(a, "a number")?.ok_or("a number")?;
            if let Some(l) = lsps2(d) {
                set(l, value);
            }
            Ok(())
        })
    }

    fn terms(&mut self, d: &mut Deployment) -> Result<()> {
        // Until the maximum is asked, it bounds nothing.
        if let Some(l) = lsps2(d) {
            l.max_payment_size_msat = i64::MAX;
        }
        let negative = |field: &'static str| move |e: &ValidationError| matches!(e, ValidationError::InvalidMsat { field: f, .. } if *f == field);
        self.term(
            "Opening fee in ppm",
            d,
            |_| false,
            |l, v| {
                l.opening_fee_ppm = v;
            },
        )?;
        self.term(
            "Minimum opening fee in msat",
            d,
            negative("lsps2.min_opening_fee_msat"),
            |l, v| l.min_opening_fee_msat = v,
        )?;
        self.term(
            "Minimum payment size in msat",
            d,
            negative("lsps2.min_payment_size_msat"),
            |l, v| l.min_payment_size_msat = v,
        )?;
        self.term(
            "Maximum payment size in msat",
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
            "Over-provisioning in ppm",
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
                        ExistingClientBuys::parse(a)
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

    fn wallet(&mut self, d: &mut Deployment) -> Result<()> {
        if stack(d).is_none() {
            return Ok(());
        }
        let fulcrum = self.yes("Run Fulcrum, an Electrum server", false)?;
        if let Some(s) = stack(d) {
            s.wallet.fulcrum_enable = fulcrum;
        }
        self.rgs(d)?;
        self.backup(d)?;
        self.proxy(d)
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
            "RGS peers, pubkey@host:port (blank for the public ones)"
        } else {
            "RGS peers, pubkey@host:port"
        };
        self.ask(
            question,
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
        )
    }

    fn secret(
        &mut self,
        question: &str,
        d: &mut Deployment,
        field: &'static str,
        set: impl Fn(&mut Deployment, &str),
    ) -> Result<()> {
        self.ask(
            &format!("{question} (path of a file outside /nix/store, not the secret)"),
            d,
            |e| matches!(e, ValidationError::InvalidSecretPath { field: f, .. } if *f == field),
            |d, a| {
                set(d, a);
                Ok(())
            },
        )
    }

    fn backup(&mut self, d: &mut Deployment) -> Result<()> {
        loop {
            let answer = self.line("Database backups: none, posix or s3 [none]")?;
            match answer.as_str() {
                "" | "none" => return Ok(()),
                "posix" => return self.posix(d),
                "s3" => return self.s3(d),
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
        self.secret(
            "Passphrase file",
            d,
            "backup.encryption.passphrase_file",
            |d, a| {
                if let Some(BackupConfig::Posix {
                    encryption_passphrase_file,
                    ..
                }) = stack(d).and_then(|s| s.backup.as_mut())
                {
                    *encryption_passphrase_file = Some(a.to_owned());
                }
            },
        )
    }

    fn s3(&mut self, d: &mut Deployment) -> Result<()> {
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
        self.ask(
            "S3 bucket",
            d,
            |e| matches!(e, ValidationError::InvalidS3Bucket { .. }),
            |d, a| {
                if let Some(s) = s3(d) {
                    a.clone_into(&mut s.bucket);
                }
                Ok(())
            },
        )?;
        self.ask(
            "S3 endpoint, host[:port]",
            d,
            |e| matches!(e, ValidationError::InvalidS3Endpoint { .. }),
            |d, a| {
                if let Some(s) = s3(d) {
                    a.clone_into(&mut s.endpoint);
                }
                Ok(())
            },
        )?;
        self.ask(
            "S3 region",
            d,
            |e| matches!(e, ValidationError::InvalidS3Region { .. }),
            |d, a| {
                if let Some(s) = s3(d) {
                    a.clone_into(&mut s.region);
                }
                Ok(())
            },
        )?;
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
        self.ask(
            &format!("S3 URI style, host or path [{default}]"),
            d,
            |e| matches!(e, ValidationError::S3HostStyleConflict { .. }),
            |d, a| {
                let style = match a {
                    "" => default,
                    _ => S3UriStyle::parse(a).ok_or("host or path")?,
                };
                if let Some(s) = s3(d) {
                    s.uri_style = style;
                }
                Ok(())
            },
        )?;
        self.ask(
            "Path prefix in the bucket, such as /my-node",
            d,
            |e| matches!(e, ValidationError::InvalidS3PathPrefix { .. }),
            |d, a| {
                if let Some(s) = s3(d) {
                    a.clone_into(&mut s.path_prefix);
                }
                Ok(())
            },
        )?;
        self.secret("S3 access key file", d, "backup.s3.key_file", |d, a| {
            if let Some(s) = s3(d) {
                a.clone_into(&mut s.key_file);
            }
        })?;
        self.secret(
            "S3 secret key file",
            d,
            "backup.s3.secret_key_file",
            |d, a| {
                if let Some(s) = s3(d) {
                    a.clone_into(&mut s.secret_key_file);
                }
            },
        )?;
        self.secret(
            "Backup passphrase file",
            d,
            "backup.encryption.passphrase_file",
            |d, a| {
                if let Some(s) = s3(d) {
                    a.clone_into(&mut s.passphrase_file);
                }
            },
        )
    }

    fn proxy(&mut self, d: &mut Deployment) -> Result<()> {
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
        loop {
            self.vhosts(d)?;
            if proxy(d).is_some_and(|p| p.vhosts().next().is_some()) {
                break;
            }
            self.say("  the proxy needs at least one domain")?;
        }
        self.tls(d)?;
        self.proxy_listener(d)
    }

    fn domain(&mut self, d: &mut Deployment, kind: VhostKind, field: &'static str) -> Result<()> {
        self.ask(
            &format!("Domain of the {kind} service (blank to not proxy it)"),
            d,
            |e| {
                matches!(e, ValidationError::InvalidDnsHostname { field: f, .. } if *f == field)
                    || matches!(e, ValidationError::ProxyDuplicateDomain { .. })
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

    fn vhosts(&mut self, d: &mut Deployment) -> Result<()> {
        self.domain(d, VhostKind::Vss, "proxy.vss.domain")?;
        if proxy(d).is_some_and(|p| p.vss.is_some()) {
            self.ask(
                "Largest VSS request body in bytes (blank for 4194304)",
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
        self.domain(d, VhostKind::Esplora, "proxy.esplora.domain")?;
        let network = d.network;
        if stack(d).is_some_and(|s| s.wallet.rgs_on(network)) {
            self.domain(d, VhostKind::Rgs, "proxy.rgs.domain")?;
        }
        Ok(())
    }

    fn tls(&mut self, d: &mut Deployment) -> Result<()> {
        loop {
            match self
                .line("TLS certificates: acme or manual [acme]")?
                .as_str()
            {
                "" | "acme" => {
                    if self.acme(d)? {
                        return Ok(());
                    }
                }
                "manual" => return self.certificates(d),
                _ => self.say("  expected acme or manual")?,
            }
        }
    }

    /// False when the certificate authority's terms are declined.
    fn acme(&mut self, d: &mut Deployment) -> Result<bool> {
        if let Some(p) = proxy(d) {
            p.tls = ProxyTls::Acme {
                email: None,
                accept_terms: false,
                dns_provider: None,
                environment_file: None,
            };
        }
        self.ask(
            "ACME account email",
            d,
            |e| {
                matches!(
                    e,
                    ValidationError::ProxyAcmeEmailRequired
                        | ValidationError::InvalidNonEmptyStr {
                            field: "proxy.acme.email"
                        }
                )
            },
            |d, a| {
                if let Some(ProxyTls::Acme { email, .. }) = proxy(d).map(|p| &mut p.tls) {
                    *email = text(a);
                }
                Ok(())
            },
        )?;
        if !self.yes("Accept the certificate authority's terms of service", false)? {
            self.say("  ACME needs the terms accepted")?;
            return Ok(false);
        }
        let provider = text(&self.line("DNS-01 provider (blank for HTTP-01)")?);
        if let Some(ProxyTls::Acme {
            accept_terms,
            dns_provider,
            ..
        }) = proxy(d).map(|p| &mut p.tls)
        {
            *accept_terms = true;
            dns_provider.clone_from(&provider);
        }
        if provider.is_some() {
            self.ask(
                "File of the DNS provider's credentials (path outside /nix/store; blank for none)",
                d,
                |e| {
                    matches!(
                        e,
                        ValidationError::InvalidSecretPath {
                            field: "proxy.acme.environment_file",
                            ..
                        }
                    )
                },
                |d, a| {
                    if let Some(ProxyTls::Acme {
                        environment_file, ..
                    }) = proxy(d).map(|p| &mut p.tls)
                    {
                        *environment_file = text(a);
                    }
                    Ok(())
                },
            )?;
        }
        Ok(true)
    }

    fn certificates(&mut self, d: &mut Deployment) -> Result<()> {
        if let Some(p) = proxy(d) {
            p.tls = ProxyTls::Manual;
        }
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
            self.secret(
                &format!("Certificate of the {kind} domain"),
                d,
                certificate,
                |d, a| {
                    if let Some(v) = proxy(d).and_then(|p| vhost(p, kind)) {
                        v.ssl_certificate = Some(a.to_owned());
                    }
                },
            )?;
            self.secret(
                &format!("Certificate key of the {kind} domain"),
                d,
                key,
                |d, a| {
                    if let Some(v) = proxy(d).and_then(|p| vhost(p, kind)) {
                        v.ssl_certificate_key = Some(a.to_owned());
                    }
                },
            )?;
        }
        Ok(())
    }

    fn proxy_listener(&mut self, d: &mut Deployment) -> Result<()> {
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
            "Proxy listen addresses (HTTP-01 needs one beyond loopback)"
        } else {
            "Proxy listen addresses (blank for loopback)"
        };
        self.ask(
            question,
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
        if proxy(d).is_some_and(|p| reachable(p.bind_addresses.as_deref())) {
            let answer = self.line("Interfaces to open the proxy's ports on (blank for none)")?;
            if let Some(p) = proxy(d) {
                p.firewall_interfaces = list(&answer);
            }
        }
        if !http01
            && !self.yes("Redirect HTTP to HTTPS", true)?
            && let Some(p) = proxy(d)
        {
            p.http_redirect = Some(false);
        }
        Ok(())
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
    p.ask(
        "Network (mainnet for wallet-backend only, mutinynet, testnet4, signet, regtest)",
        &mut d,
        |e| matches!(e, ValidationError::MainnetUnsupported { .. }),
        |d, a| {
            d.network = Network::parse(a).ok_or("a network name")?;
            Ok(())
        },
    )?;
    let mut downgrade = downgrade;
    if downgrade == Downgrade::Refuse
        && let Some(existing) = existing
        && let Err(risk) = check_fork_downgrade(existing, d.profile.kind(), d.network)
    {
        p.say(format_args!("warning: {risk}"))?;
        if p.line("Type `downgrade` to continue")? != "downgrade" {
            return Err(PromptError::ForkDowngradeDeclined);
        }
        downgrade = Downgrade::Allow;
    }
    p.host(&mut d)?;
    p.bitcoind(&mut d)?;
    p.node(&mut d)?;
    p.lsps2(&mut d)?;
    p.wallet(&mut d)?;

    let errors = validate(&d);
    if !errors.is_empty() {
        return Err(PromptError::Invalid { errors });
    }
    p.say(format_args!("\n{}", render(&d)))?;
    for w in warnings(&d) {
        p.say(format_args!("warning: {w}"))?;
    }
    if !p.yes("Write this deployment", false)? {
        return Err(PromptError::SummaryDeclined);
    }
    Ok((d, downgrade))
}

#[cfg(test)]
mod tests;
