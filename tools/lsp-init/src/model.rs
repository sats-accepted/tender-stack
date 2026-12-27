//! Spec 11: the values of `lsp.toml` that `lsp-init` can write.

use std::fmt;

macro_rules! keyword_enum {
    ($(#[$doc:meta])* $name:ident { $($variant:ident => $text:literal),+ $(,)? }) => {
        $(#[$doc])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum $name {
            $($variant),+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$variant),+];

            pub fn as_str(self) -> &'static str {
                match self {
                    $(Self::$variant => $text),+
                }
            }

            pub fn parse(text: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|v| v.as_str() == text)
            }

            pub fn parse_ignoring_case(text: &str) -> Option<Self> {
                Self::ALL
                    .iter()
                    .copied()
                    .find(|v| v.as_str().eq_ignore_ascii_case(text))
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(self.as_str())
            }
        }
    };
}

keyword_enum!(Network {
    Mainnet => "mainnet",
    Mutinynet => "mutinynet",
    Testnet4 => "testnet4",
    Signet => "signet",
    Regtest => "regtest",
});

keyword_enum!(ProfileKind {
    PrivateNode => "private-node",
    RoutingNode => "routing-node",
    WalletBackend => "wallet-backend",
    FullLsp => "full-lsp",
});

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

impl Network {
    /// `p2pPort` of nix/bitcoind/module.nix.
    pub fn bitcoind_p2p_port(self) -> u16 {
        match self {
            Self::Mainnet => 8333,
            Self::Mutinynet => 38333,
            Self::Testnet4 => 48333,
            Self::Signet => 58333,
            Self::Regtest => 18444,
        }
    }

    /// `p2pPort` of nix/ldk-server/module.nix, which has no mainnet instance.
    pub fn node_p2p_port(self) -> Option<u16> {
        match self {
            Self::Mainnet => None,
            Self::Mutinynet => Some(39735),
            Self::Testnet4 => Some(49735),
            Self::Signet => Some(59735),
            Self::Regtest => Some(19735),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deployment {
    pub network: Network,
    pub host: HostConfig,
    pub bitcoind: BitcoindConfig,
    pub profile: ProfileConfig,
}

impl Deployment {
    /// The files `lsp.toml` names, which the target host must provide, with their keys.
    pub fn secret_paths(&self) -> Vec<(String, &str)> {
        let Some(stack) = self.profile.wallet_stack() else {
            return Vec::new();
        };
        let mut paths: Vec<(String, Option<&str>)> = Vec::new();
        let mut add = |key: &str, path| paths.push((key.to_owned(), path));
        match &stack.backup {
            None => {}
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
        if let Some(proxy) = &stack.proxy {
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
        paths
            .into_iter()
            .filter_map(|(key, path)| Some((key, path?)))
            .collect()
    }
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
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RoutingNodeConfig {
    pub alias: String,
    pub announcement_addresses: Option<Vec<String>>,
    pub listener: NodeListener,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FullLspConfig {
    pub alias: Option<String>,
    pub announcement_addresses: Option<Vec<String>>,
    pub listener: NodeListener,
    pub lsps2: Lsps2Config,
    pub stack: WalletStack,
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
    /// The schedule `templates/default/lsp.toml` ships.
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
    /// Spec 09: RGS is on by default where it has public peers.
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
