//! Spec: specs/deployment-and-bootstrap.md: the values of `tender-stack.toml` that `tender-stack init` can write.

use std::collections::BTreeMap;

use tender_stack_core::keyword_enum;
pub use tender_stack_core::types::{Network, ProfileKind};

keyword_enum!(LogLevel {
    Off => "Off",
    Error => "Error",
    Warn => "Warn",
    Info => "Info",
    Debug => "Debug",
    Trace => "Trace",
});

keyword_enum!(ExistingClientBuys {
    Open => "open",
    SpliceOrFail => "splice_or_fail",
    SpliceOrOpen => "splice_or_open",
});

keyword_enum!(S3UriStyle {
    Host => "host",
    Path => "path",
});

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deployment {
    pub network: Network,
    pub host: HostConfig,
    pub bitcoind: BitcoindConfig,
    pub profile: ProfileConfig,
    pub metrics: Option<MetricsConfig>,
}

impl Deployment {
    /// The files `tender-stack.toml` names, which the target host must provide, with their keys.
    pub fn secret_paths(&self) -> Vec<(String, &str)> {
        let mut paths: Vec<(String, Option<&str>)> = Vec::new();
        let mut add = |key: &str, path| paths.push((key.to_owned(), path));
        let stack = self.profile.wallet_stack();
        match stack.and_then(|s| s.backup.as_ref()) {
            None | Some(BackupConfig::AcknowledgedNone) => {}
            Some(BackupConfig::Posix {
                encryption_passphrase_file,
                ..
            }) => add(
                "backup.encryption.passphrase_file",
                encryption_passphrase_file.as_deref(),
            ),
            Some(BackupConfig::S3(s3)) => {
                add("backup.s3.key_file", Some(&s3.key_file));
                add("backup.s3.secret_key_file", Some(&s3.secret_key_file));
                add(
                    "backup.encryption.passphrase_file",
                    Some(&s3.passphrase_file),
                );
            }
        }
        if let Some(proxy) = stack.and_then(|s| s.proxy.as_ref()) {
            if let ProxyTls::Acme {
                environment_file, ..
            } = &proxy.tls
            {
                add("proxy.acme.environment_file", environment_file.as_deref());
            }
            for (kind, v) in proxy.vhosts() {
                add(
                    &format!("proxy.{kind}.ssl_certificate"),
                    v.ssl_certificate.as_deref(),
                );
                add(
                    &format!("proxy.{kind}.ssl_certificate_key"),
                    v.ssl_certificate_key.as_deref(),
                );
            }
        }
        add(
            "metrics.remote_write_bearer_token_file",
            self.metrics
                .as_ref()
                .and_then(|m| m.remote_write_bearer_token_file.as_deref()),
        );
        paths
            .into_iter()
            .filter_map(|(key, path)| Some((key, path?)))
            .collect()
    }
}

/// The `[metrics]` table, whose presence turns metrics on.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MetricsConfig {
    pub node_exporter_port: Option<u16>,
    /// Turns vmagent on; `validate` refuses the keys below without it.
    pub remote_write_url: Option<String>,
    pub remote_write_bearer_token_file: Option<String>,
    pub scrape_interval: Option<String>,
    pub max_disk_usage_per_url: Option<String>,
    pub external_labels: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostConfig {
    pub hostname: Option<String>,
    pub hardened: bool,
}

impl Default for HostConfig {
    fn default() -> Self {
        Self {
            hostname: None,
            hardened: true,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BitcoindConfig {
    pub txindex: Option<bool>,
    /// MiB.
    pub db_cache: Option<u16>,
    pub p2p: Option<BitcoindP2pConfig>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BitcoindP2pConfig {
    pub listen: Option<bool>,
    pub port: Option<u16>,
    pub bind: Option<Vec<String>>,
    pub firewall_interfaces: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProfileConfig {
    PrivateNode(PrivateNodeConfig),
    RoutingNode(RoutingNodeConfig),
    WalletBackend(WalletStack),
    FullLsp(FullLspConfig),
}

impl ProfileConfig {
    pub fn kind(&self) -> ProfileKind {
        match self {
            Self::PrivateNode(_) => ProfileKind::PrivateNode,
            Self::RoutingNode(_) => ProfileKind::RoutingNode,
            Self::WalletBackend(_) => ProfileKind::WalletBackend,
            Self::FullLsp(_) => ProfileKind::FullLsp,
        }
    }

    /// The wallet backend's tables, which `full-lsp` runs too.
    pub fn wallet_stack(&self) -> Option<&WalletStack> {
        match self {
            Self::PrivateNode(_) | Self::RoutingNode(_) => None,
            Self::WalletBackend(stack) => Some(stack),
            Self::FullLsp(full) => Some(&full.stack),
        }
    }

    /// The `[[peers]]` entries, which `wallet-backend` cannot hold.
    pub fn peers(&self) -> &[Peer] {
        match self {
            Self::PrivateNode(n) => &n.peers,
            Self::RoutingNode(n) => &n.peers,
            Self::FullLsp(full) => &full.peers,
            Self::WalletBackend(_) => &[],
        }
    }
}

/// A channel to open, one `[[peers]]` table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Peer {
    /// `<node id>@host:port`.
    pub uri: String,
    pub capacity_sats: u64,
    pub announce: Option<bool>,
    pub min_channel_sats: Option<u64>,
}

impl Peer {
    /// The whole `uri` when it has no `@`.
    pub fn node_id(&self) -> &str {
        self.uri.split_once('@').map_or(&self.uri, |(id, _)| id)
    }
}

/// The `[node]` keys every profile with a node takes.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NodeListener {
    pub bind_address: Option<String>,
    pub firewall_interfaces: Option<Vec<String>>,
    pub log_level: Option<LogLevel>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PrivateNodeConfig {
    pub listener: NodeListener,
    pub peers: Vec<Peer>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoutingNodeConfig {
    pub alias: String,
    pub announcement_addresses: Option<Vec<String>>,
    pub listener: NodeListener,
    pub peers: Vec<Peer>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FullLspConfig {
    pub alias: Option<String>,
    pub announcement_addresses: Option<Vec<String>>,
    pub listener: NodeListener,
    pub lsps2: Lsps2Config,
    pub stack: WalletStack,
    pub peers: Vec<Peer>,
}

/// `msat` fields are Nix's signed 64-bit integers, so 0 to `i64::MAX` is valid.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Lsps2Config {
    pub advertise_service: bool,
    pub opening_fee_ppm: u32,
    pub min_opening_fee_msat: i64,
    pub min_payment_size_msat: i64,
    pub max_payment_size_msat: i64,
    pub over_provisioning_ppm: u32,
    /// Blocks.
    pub min_channel_lifetime: Option<u32>,
    /// Blocks.
    pub max_client_to_self_delay: Option<u32>,
    pub client_trusts_lsp: Option<bool>,
    pub disable_client_reserve: Option<bool>,
    pub existing_client_buys: Option<ExistingClientBuys>,
    /// Confirmations.
    pub inbound_splice_min_depth: Option<u32>,
}

impl Lsps2Config {
    /// The schedule `templates/default/tender-stack.toml` ships.
    pub fn default_preset() -> Self {
        Self {
            advertise_service: false,
            opening_fee_ppm: 10_000,
            min_opening_fee_msat: 0,
            min_payment_size_msat: 1_010_102,
            max_payment_size_msat: 250_000_000,
            over_provisioning_ppm: 1_000_000,
            min_channel_lifetime: None,
            max_client_to_self_delay: None,
            client_trusts_lsp: None,
            disable_client_reserve: None,
            existing_client_buys: None,
            inbound_splice_min_depth: None,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WalletStack {
    pub wallet: WalletBackendConfig,
    pub backup: Option<BackupConfig>,
    pub proxy: Option<ProxyConfig>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WalletBackendConfig {
    pub fulcrum_enable: bool,
    pub rgs_enable: Option<bool>,
    pub rgs_peers: Option<Vec<String>>,
}

impl WalletBackendConfig {
    /// specs/architecture.md: RGS is on by default where it has public peers.
    pub fn rgs_on(&self, network: Network) -> bool {
        network != Network::Testnet4
            && self
                .rgs_enable
                .unwrap_or(matches!(network, Network::Mainnet | Network::Mutinynet))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BackupConfig {
    Posix {
        directory: String,
        encryption_passphrase_file: Option<String>,
    },
    /// S3 repositories are always encrypted, so the passphrase is not optional.
    S3(S3Backup),
    /// Disposable setups only: explicitly acknowledges running VSS without backups.
    AcknowledgedNone,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct S3Backup {
    pub passphrase_file: String,
    pub bucket: String,
    pub endpoint: String,
    pub region: String,
    pub key_file: String,
    pub secret_key_file: String,
    pub uri_style: S3UriStyle,
    pub path_prefix: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ProxyTls {
    Acme {
        email: Option<String>,
        accept_terms: bool,
        dns_provider: Option<String>,
        environment_file: Option<String>,
    },
    Manual,
}

keyword_enum!(VhostKind {
    Vss => "vss",
    Esplora => "esplora",
    Rgs => "rgs",
});

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VhostConfig {
    pub domain: String,
    pub ssl_certificate: Option<String>,
    pub ssl_certificate_key: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VssVhostConfig {
    pub vhost: VhostConfig,
    /// Bytes.
    pub max_request_body_size: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProxyConfig {
    pub bind_addresses: Option<Vec<String>>,
    pub firewall_interfaces: Option<Vec<String>>,
    pub http_redirect: Option<bool>,
    pub tls: ProxyTls,
    pub vss: Option<VssVhostConfig>,
    pub esplora: Option<VhostConfig>,
    pub rgs: Option<VhostConfig>,
}

impl ProxyConfig {
    pub fn vhosts(&self) -> impl Iterator<Item = (VhostKind, &VhostConfig)> {
        [
            self.vss.as_ref().map(|v| (VhostKind::Vss, &v.vhost)),
            self.esplora.as_ref().map(|v| (VhostKind::Esplora, v)),
            self.rgs.as_ref().map(|v| (VhostKind::Rgs, v)),
        ]
        .into_iter()
        .flatten()
    }
}
