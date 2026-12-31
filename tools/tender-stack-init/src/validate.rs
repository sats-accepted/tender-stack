//! Spec: specs/deployment-and-bootstrap.md: every rule the modules hold `tender-stack.toml` to, checked before it is written.

use std::fmt;
use std::net::{Ipv4Addr, Ipv6Addr};

use crate::model::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IpReason {
    NotAnAddress,
    DottedIpv6,
    LinkLocal,
    Ipv4Mapped,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SecretPathReason {
    NotAbsolute,
    Percent,
    ControlCharacter,
    InNixStore,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum S3HostStyleReason {
    IpEndpoint,
    DottedBucket,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ValidationError {
    MainnetUnsupported {
        profile: ProfileKind,
    },
    InvalidHostname {
        value: String,
    },
    InvalidAlias {
        value: String,
    },
    InvalidDbCache {
        value: u16,
    },
    InvalidP2pPort {
        value: u16,
    },
    InvalidInterface {
        field: &'static str,
        value: String,
    },
    AcmeDomainSingleLabel {
        field: &'static str,
        value: String,
    },
    InvalidAcmeEmail {
        value: String,
    },
    InvalidDnsProvider {
        value: String,
    },
    InvalidMsat {
        field: &'static str,
        value: i64,
    },
    InvalidIp {
        field: &'static str,
        value: String,
        reason: IpReason,
    },
    InvalidDnsHostname {
        field: &'static str,
        value: String,
    },
    InvalidSocketAddress {
        value: String,
    },
    TooManyDnsAnnouncements {
        count: usize,
    },
    InvalidRgsPeer {
        value: String,
    },
    InvalidPeerUri {
        value: String,
    },
    InvalidPeerSats {
        field: &'static str,
        value: u64,
        min: u64,
    },
    DuplicatePeer {
        node_id: String,
    },
    PeerCapacityBelowMinimum {
        node_id: String,
        capacity_sats: u64,
        min_channel_sats: u64,
    },
    PeerAnnounceUnannouncedNode {
        node_id: String,
        profile: ProfileKind,
    },
    /// Holds no value: a secret pasted where its file belongs must not be echoed.
    InvalidSecretPath {
        field: &'static str,
        reason: SecretPathReason,
    },
    InvalidDirectoryPath {
        field: &'static str,
        value: String,
    },
    InvalidS3Bucket {
        value: String,
    },
    InvalidS3Endpoint {
        value: String,
    },
    InvalidS3Region {
        value: String,
    },
    InvalidS3PathPrefix {
        value: String,
    },
    InvalidNonEmptyStr {
        field: &'static str,
    },
    InvalidMaxRequestBodySize {
        value: u32,
    },
    EmptyList {
        field: &'static str,
    },
    NodeFirewallRequiresNonLoopback,
    AnnouncementRequiresAlias,
    BitcoindP2pRequiresListen {
        field: &'static str,
    },
    BitcoindP2pFirewallRequiresNonLoopback,
    ProxyFirewallRequiresNonLoopback,
    ProxyHttp01RequiresNonLoopback,
    ProxyHttp01RequiresHttpRedirect,
    ProxyAcmeEnvRequiresDnsProvider,
    ProxyNoVhosts,
    ProxyAcmeEmailRequired,
    ProxyAcmeRequiresAcceptTerms,
    ProxyManualRequiresCerts {
        vhost: VhostKind,
    },
    ProxyAcmeForbidsManualCerts {
        vhost: VhostKind,
    },
    ProxyRgsUnsupportedOnTestnet4,
    ProxyRgsWhileRgsOff,
    ProxyDuplicateDomain {
        domain: String,
    },
    S3HostStyleConflict {
        reason: S3HostStyleReason,
    },
    BackupDirForbidden {
        path: String,
        repository: String,
        overlaps: String,
    },
    MainnetBackupRequired,
    ClientTrustsLspIncompatible {
        existing_client_buys: Option<ExistingClientBuys>,
    },
    Lsps2PaymentBounds {
        min_msat: i64,
        max_msat: i64,
    },
    RgsUnsupportedOnTestnet4 {
        field: &'static str,
    },
    RgsPeersWhileRgsOff,
    RgsPeersRequiredOnNetwork {
        network: Network,
    },
    /// Holds no value: a URL with userinfo carries a password.
    InvalidRemoteWriteUrl,
    InvalidScrapeInterval {
        value: String,
    },
    InvalidDiskUsage {
        value: String,
    },
    InvalidLabelName {
        name: String,
    },
    InvalidLabelValue {
        name: String,
    },
    MetricsRequiresRemoteWrite {
        field: &'static str,
    },
}

impl fmt::Display for ValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MainnetUnsupported { profile } => write!(
                f,
                "network mainnet is not offered with profile {profile}: ldk-server has no mainnet instance"
            ),
            Self::MainnetBackupRequired => f.write_str(
                "network mainnet requires PostgreSQL backups so mainnet VSS state is not lost: configure --backup-posix or --backup-s3-*, or pass --acknowledge-no-backup only for disposable test setups",
            ),
            Self::InvalidHostname { value } => write!(
                f,
                "host.hostname {value:?} is not 1 to 63 letters, digits and inner hyphens"
            ),
            Self::InvalidAlias { value } => write!(
                f,
                "node.alias {value:?} must be 1 to 32 bytes, not all spaces and without line breaks"
            ),
            Self::InvalidDbCache { value } => {
                write!(f, "bitcoind.db_cache {value} is outside 4 to 16384")
            }
            Self::InvalidP2pPort { value } => {
                write!(f, "bitcoind.p2p.port {value} is outside 1 to 65535")
            }
            Self::InvalidInterface { field, value } => write!(
                f,
                "{field} {value:?} is not an interface name: 1 to 15 letters, digits, '.', '_' and '-', such as eth0 or enp1s0"
            ),
            Self::AcmeDomainSingleLabel { field, value } => write!(
                f,
                "{field} {value:?} is a single label: ACME needs a fully qualified domain name"
            ),
            Self::InvalidAcmeEmail { value } => write!(
                f,
                "proxy.acme.email {value:?} is not an address such as admin@example.com"
            ),
            Self::InvalidDnsProvider { value } => write!(
                f,
                "proxy.acme.dns_provider {value:?} is not a lego provider code, such as cloudflare, route53 or rfc2136"
            ),
            Self::InvalidMsat { field, value } => write!(f, "{field} {value} is negative"),
            Self::InvalidIp {
                field,
                value,
                reason,
            } => {
                let why = match reason {
                    IpReason::NotAnAddress => "is not an IPv4 or IPv6 address",
                    IpReason::DottedIpv6 => "writes an IPv6 address with a dotted IPv4 tail",
                    IpReason::LinkLocal => "is a link-local address",
                    IpReason::Ipv4Mapped => "is an IPv4-mapped IPv6 address",
                };
                write!(f, "{field} {value:?} {why}")
            }
            Self::InvalidDnsHostname { field, value } => {
                write!(f, "{field} {value:?} is not a DNS hostname")
            }
            Self::InvalidSocketAddress { value } => write!(
                f,
                "node.announcement_addresses {value:?} is not ipv4:port, [ipv6]:port, a v3 .onion:port or hostname:port"
            ),
            Self::TooManyDnsAnnouncements { count } => write!(
                f,
                "node.announcement_addresses names {count} DNS hostnames: BOLT #7 allows one"
            ),
            Self::InvalidRgsPeer { value } => write!(
                f,
                "wallet_backend.rgs.peers {value:?} is not <node id: 02 or 03 and 64 lowercase hex>@host:port, port 1 to 65535"
            ),
            Self::InvalidPeerUri { value } => write!(
                f,
                "peers.uri {value:?} is not <node id: 02 or 03 and 64 lowercase hex>@host:port, port 1 to 65535"
            ),
            Self::InvalidPeerSats { field, value, min } => {
                write!(f, "{field} {value} is outside {min} to {MAX_PEER_SATS}")
            }
            Self::DuplicatePeer { node_id } => {
                write!(f, "peers lists node {node_id} more than once")
            }
            Self::PeerCapacityBelowMinimum {
                node_id,
                capacity_sats,
                min_channel_sats,
            } => write!(
                f,
                "peer {node_id}: capacity_sats {capacity_sats} is below min_channel_sats {min_channel_sats}"
            ),
            Self::PeerAnnounceUnannouncedNode { node_id, profile } => write!(
                f,
                "peer {node_id}: announce = true needs a node that can announce, which this {profile} is not: set node.alias on routing-node or full-lsp, or remove announce"
            ),
            Self::InvalidSecretPath { field, reason } => {
                let why = match reason {
                    SecretPathReason::NotAbsolute => "must be an absolute path to a file",
                    SecretPathReason::Percent => "must not contain '%'",
                    SecretPathReason::ControlCharacter => {
                        "must not contain a line break or NUL byte"
                    }
                    SecretPathReason::InNixStore => "must be outside /nix/store",
                };
                write!(f, "{field} {why}")
            }
            Self::InvalidDirectoryPath { field, value } => write!(
                f,
                "{field} {value:?} must be absolute, without trailing slash, hidden or dot component, space, quote, '%' or backslash"
            ),
            Self::InvalidS3Bucket { value } => write!(
                f,
                "backup.s3.bucket {value:?} is not 3 to 63 of a-z, 0-9, '.' and '-', starting and ending alphanumeric"
            ),
            Self::InvalidS3Endpoint { value } => write!(
                f,
                "backup.s3.endpoint {value:?} is not host[:port] or https://host[:port]"
            ),
            Self::InvalidS3Region { value } => write!(
                f,
                "backup.s3.region {value:?} is not letters, digits, '_' and '-'"
            ),
            Self::InvalidS3PathPrefix { value } => write!(
                f,
                "backup.s3.path_prefix {value:?} must start with '/', without '//', trailing slash, space or '='"
            ),
            Self::InvalidNonEmptyStr { field } => write!(f, "{field} is blank"),
            Self::InvalidMaxRequestBodySize { value } => write!(
                f,
                "proxy.vss.max_request_body_size {value} is outside 1 to 1073741824"
            ),
            Self::EmptyList { field } => write!(f, "{field} is an empty list"),
            Self::NodeFirewallRequiresNonLoopback => f.write_str(
                "node.firewall_interfaces opens a port the node does not listen on: set node.bind_address beyond loopback",
            ),
            Self::AnnouncementRequiresAlias => {
                f.write_str("node.announcement_addresses requires node.alias")
            }
            Self::BitcoindP2pRequiresListen { field } => {
                write!(f, "{field} requires bitcoind.p2p.listen = true")
            }
            Self::BitcoindP2pFirewallRequiresNonLoopback => f.write_str(
                "bitcoind.p2p.firewall_interfaces is set but bitcoind.p2p.bind is loopback only",
            ),
            Self::ProxyFirewallRequiresNonLoopback => f.write_str(
                "proxy.firewall_interfaces is set but proxy.bind_addresses is loopback only",
            ),
            Self::ProxyHttp01RequiresNonLoopback => f.write_str(
                "ACME HTTP-01 needs a non-loopback proxy.bind_addresses, or set proxy.acme.dns_provider",
            ),
            Self::ProxyHttp01RequiresHttpRedirect => {
                f.write_str("ACME HTTP-01 needs proxy.http_redirect, or set proxy.acme.dns_provider")
            }
            Self::ProxyAcmeEnvRequiresDnsProvider => {
                f.write_str("proxy.acme.environment_file requires proxy.acme.dns_provider")
            }
            Self::ProxyNoVhosts => {
                f.write_str("[proxy] needs at least one of [proxy.vss], [proxy.esplora], [proxy.rgs]")
            }
            Self::ProxyAcmeEmailRequired => f.write_str("ACME requires proxy.acme.email"),
            Self::ProxyAcmeRequiresAcceptTerms => {
                f.write_str("ACME requires proxy.acme.accept_terms = true")
            }
            Self::ProxyManualRequiresCerts { vhost } => write!(
                f,
                "manual TLS requires both proxy.{vhost}.ssl_certificate and ssl_certificate_key"
            ),
            Self::ProxyAcmeForbidsManualCerts { vhost } => write!(
                f,
                "proxy.{vhost} sets a certificate while ACME is on: use one or the other"
            ),
            Self::ProxyRgsUnsupportedOnTestnet4 => {
                f.write_str("[proxy.rgs] is not allowed on testnet4, which RGS does not serve")
            }
            Self::ProxyRgsWhileRgsOff => f.write_str("[proxy.rgs] is set while RGS is off"),
            Self::ProxyDuplicateDomain { domain } => {
                write!(f, "proxy domain {domain:?} is used by more than one vhost")
            }
            Self::S3HostStyleConflict { reason } => {
                let what = match reason {
                    S3HostStyleReason::IpEndpoint => "an IP endpoint",
                    S3HostStyleReason::DottedBucket => "a dotted bucket name",
                };
                write!(f, "backup.s3.uri_style host cannot be used with {what}: use path")
            }
            Self::BackupDirForbidden {
                path,
                repository,
                overlaps,
            } => write!(
                f,
                "backup.directory {path:?} puts {repository:?} over {overlaps:?}: use a directory outside it, ideally on another disk"
            ),
            Self::ClientTrustsLspIncompatible {
                existing_client_buys,
            } => {
                let value = existing_client_buys.map_or("unset", ExistingClientBuys::as_str);
                write!(
                    f,
                    "lsps2.client_trusts_lsp needs lsps2.existing_client_buys open or splice_or_open, not {value}"
                )
            }
            Self::Lsps2PaymentBounds { min_msat, max_msat } => write!(
                f,
                "lsps2.min_payment_size_msat {min_msat} is above max_payment_size_msat {max_msat}"
            ),
            Self::RgsUnsupportedOnTestnet4 { field } => {
                write!(f, "{field} is not allowed on testnet4, which RGS does not serve")
            }
            Self::RgsPeersWhileRgsOff => {
                f.write_str("wallet_backend.rgs.peers is set while RGS is off")
            }
            Self::RgsPeersRequiredOnNetwork { network } => write!(
                f,
                "RGS on {network} has no public peers: set wallet_backend.rgs.peers"
            ),
            Self::InvalidRemoteWriteUrl => f.write_str(
                "metrics.remote_write_url is not an http or https URL without userinfo, spaces or commas",
            ),
            Self::InvalidScrapeInterval { value } => write!(
                f,
                "metrics.scrape_interval {value:?} is not a duration such as 30s, 5m or 1h"
            ),
            Self::InvalidDiskUsage { value } => write!(
                f,
                "metrics.max_disk_usage_per_url {value:?} is not a size such as 500MB or 1GiB"
            ),
            Self::InvalidLabelName { name } => write!(
                f,
                "metrics.external_labels name {name:?} must be a letter, then letters, digits and '_'"
            ),
            Self::InvalidLabelValue { name } => write!(
                f,
                "metrics.external_labels.{name} must hold no control character"
            ),
            Self::MetricsRequiresRemoteWrite { field } => {
                write!(f, "{field} requires metrics.remote_write_url")
            }
        }
    }
}

impl std::error::Error for ValidationError {}

impl ValidationError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::MainnetUnsupported { .. } => "mainnet_unsupported",
            Self::InvalidHostname { .. } => "invalid_hostname",
            Self::InvalidAlias { .. } => "invalid_alias",
            Self::InvalidDbCache { .. } => "invalid_db_cache",
            Self::InvalidP2pPort { .. } => "invalid_p2p_port",
            Self::InvalidInterface { .. } => "invalid_interface",
            Self::AcmeDomainSingleLabel { .. } => "acme_domain_single_label",
            Self::InvalidAcmeEmail { .. } => "invalid_acme_email",
            Self::InvalidDnsProvider { .. } => "invalid_dns_provider",
            Self::InvalidMsat { .. } => "invalid_msat",
            Self::InvalidIp { .. } => "invalid_ip",
            Self::InvalidDnsHostname { .. } => "invalid_dns_hostname",
            Self::InvalidSocketAddress { .. } => "invalid_socket_address",
            Self::TooManyDnsAnnouncements { .. } => "too_many_dns_announcements",
            Self::InvalidRgsPeer { .. } => "invalid_rgs_peer",
            Self::InvalidPeerUri { .. } => "invalid_peer_uri",
            Self::InvalidPeerSats { .. } => "invalid_peer_sats",
            Self::DuplicatePeer { .. } => "duplicate_peer",
            Self::PeerCapacityBelowMinimum { .. } => "peer_capacity_below_minimum",
            Self::PeerAnnounceUnannouncedNode { .. } => "peer_announce_unannounced_node",
            Self::InvalidSecretPath { .. } => "invalid_secret_path",
            Self::InvalidDirectoryPath { .. } => "invalid_directory_path",
            Self::InvalidS3Bucket { .. } => "invalid_s3_bucket",
            Self::InvalidS3Endpoint { .. } => "invalid_s3_endpoint",
            Self::InvalidS3Region { .. } => "invalid_s3_region",
            Self::InvalidS3PathPrefix { .. } => "invalid_s3_path_prefix",
            Self::InvalidNonEmptyStr { .. } => "invalid_non_empty_str",
            Self::InvalidMaxRequestBodySize { .. } => "invalid_max_request_body_size",
            Self::EmptyList { .. } => "empty_list",
            Self::NodeFirewallRequiresNonLoopback => "node_firewall_requires_non_loopback",
            Self::AnnouncementRequiresAlias => "announcement_requires_alias",
            Self::BitcoindP2pRequiresListen { .. } => "bitcoind_p2p_requires_listen",
            Self::BitcoindP2pFirewallRequiresNonLoopback => {
                "bitcoind_p2p_firewall_requires_non_loopback"
            }
            Self::ProxyFirewallRequiresNonLoopback => "proxy_firewall_requires_non_loopback",
            Self::ProxyHttp01RequiresNonLoopback => "proxy_http01_requires_non_loopback",
            Self::ProxyHttp01RequiresHttpRedirect => "proxy_http01_requires_http_redirect",
            Self::ProxyAcmeEnvRequiresDnsProvider => "proxy_acme_env_requires_dns_provider",
            Self::ProxyNoVhosts => "proxy_no_vhosts",
            Self::ProxyAcmeEmailRequired => "proxy_acme_email_required",
            Self::ProxyAcmeRequiresAcceptTerms => "proxy_acme_requires_accept_terms",
            Self::ProxyManualRequiresCerts { .. } => "proxy_manual_requires_certs",
            Self::ProxyAcmeForbidsManualCerts { .. } => "proxy_acme_forbids_manual_certs",
            Self::ProxyRgsUnsupportedOnTestnet4 => "proxy_rgs_unsupported_on_testnet4",
            Self::ProxyRgsWhileRgsOff => "proxy_rgs_while_rgs_off",
            Self::ProxyDuplicateDomain { .. } => "proxy_duplicate_domain",
            Self::S3HostStyleConflict { .. } => "s3_host_style_conflict",
            Self::BackupDirForbidden { .. } => "backup_dir_forbidden",
            Self::MainnetBackupRequired => "mainnet_backup_required",
            Self::ClientTrustsLspIncompatible { .. } => "client_trusts_lsp_incompatible",
            Self::Lsps2PaymentBounds { .. } => "lsps2_payment_bounds",
            Self::RgsUnsupportedOnTestnet4 { .. } => "rgs_unsupported_on_testnet4",
            Self::RgsPeersWhileRgsOff => "rgs_peers_while_rgs_off",
            Self::RgsPeersRequiredOnNetwork { .. } => "rgs_peers_required_on_network",
            Self::InvalidRemoteWriteUrl => "invalid_remote_write_url",
            Self::InvalidScrapeInterval { .. } => "invalid_scrape_interval",
            Self::InvalidDiskUsage { .. } => "invalid_disk_usage",
            Self::InvalidLabelName { .. } => "invalid_label_name",
            Self::InvalidLabelValue { .. } => "invalid_label_value",
            Self::MetricsRequiresRemoteWrite { .. } => "metrics_requires_remote_write",
        }
    }

    /// The `tender-stack.toml` key or table at fault.
    pub fn field(&self) -> Option<String> {
        let field = match self {
            Self::InvalidInterface { field, .. }
            | Self::AcmeDomainSingleLabel { field, .. }
            | Self::InvalidMsat { field, .. }
            | Self::InvalidIp { field, .. }
            | Self::InvalidDnsHostname { field, .. }
            | Self::InvalidSecretPath { field, .. }
            | Self::InvalidDirectoryPath { field, .. }
            | Self::InvalidNonEmptyStr { field }
            | Self::BitcoindP2pRequiresListen { field }
            | Self::MetricsRequiresRemoteWrite { field }
            | Self::EmptyList { field } => field,
            // This one's `field` carries the refused setting too.
            Self::RgsUnsupportedOnTestnet4 { field } => field.split(' ').next().unwrap_or(field),
            Self::ProxyManualRequiresCerts { vhost }
            | Self::ProxyAcmeForbidsManualCerts { vhost } => {
                return Some(format!("proxy.{vhost}"));
            }
            Self::ProxyDuplicateDomain { .. } => return None,
            Self::MainnetUnsupported { .. } => "network",
            Self::InvalidHostname { .. } => "host.hostname",
            Self::InvalidAlias { .. } => "node.alias",
            Self::InvalidDbCache { .. } => "bitcoind.db_cache",
            Self::InvalidP2pPort { .. } => "bitcoind.p2p.port",
            Self::InvalidAcmeEmail { .. } => "proxy.acme.email",
            Self::InvalidDnsProvider { .. } => "proxy.acme.dns_provider",
            Self::InvalidSocketAddress { .. } => "node.announcement_addresses",
            Self::TooManyDnsAnnouncements { .. } => "node.announcement_addresses",
            Self::InvalidRgsPeer { .. } => "wallet_backend.rgs.peers",
            Self::InvalidPeerUri { .. } => "peers.uri",
            Self::InvalidPeerSats { field, .. } => field,
            Self::DuplicatePeer { .. } => "peers",
            Self::PeerCapacityBelowMinimum { .. } => "peers.capacity_sats",
            Self::PeerAnnounceUnannouncedNode { .. } => "peers.announce",
            Self::InvalidS3Bucket { .. } => "backup.s3.bucket",
            Self::InvalidS3Endpoint { .. } => "backup.s3.endpoint",
            Self::InvalidS3Region { .. } => "backup.s3.region",
            Self::InvalidS3PathPrefix { .. } => "backup.s3.path_prefix",
            Self::InvalidMaxRequestBodySize { .. } => "proxy.vss.max_request_body_size",
            Self::NodeFirewallRequiresNonLoopback => "node.firewall_interfaces",
            Self::AnnouncementRequiresAlias => "node.announcement_addresses",
            Self::BitcoindP2pFirewallRequiresNonLoopback => "bitcoind.p2p.firewall_interfaces",
            Self::ProxyFirewallRequiresNonLoopback => "proxy.firewall_interfaces",
            Self::ProxyHttp01RequiresNonLoopback => "proxy.bind_addresses",
            Self::ProxyHttp01RequiresHttpRedirect => "proxy.http_redirect",
            Self::ProxyAcmeEnvRequiresDnsProvider => "proxy.acme.environment_file",
            Self::ProxyNoVhosts => "proxy",
            Self::ProxyAcmeEmailRequired => "proxy.acme.email",
            Self::ProxyAcmeRequiresAcceptTerms => "proxy.acme.accept_terms",
            Self::ProxyRgsUnsupportedOnTestnet4 => "proxy.rgs",
            Self::ProxyRgsWhileRgsOff => "proxy.rgs",
            Self::S3HostStyleConflict { .. } => "backup.s3.uri_style",
            Self::BackupDirForbidden { .. } => "backup.directory",
            Self::MainnetBackupRequired => "backup",
            Self::ClientTrustsLspIncompatible { .. } => "lsps2.client_trusts_lsp",
            Self::Lsps2PaymentBounds { .. } => "lsps2.min_payment_size_msat",
            Self::RgsPeersWhileRgsOff => "wallet_backend.rgs.peers",
            Self::RgsPeersRequiredOnNetwork { .. } => "wallet_backend.rgs.peers",
            Self::InvalidRemoteWriteUrl => "metrics.remote_write_url",
            Self::InvalidScrapeInterval { .. } => "metrics.scrape_interval",
            Self::InvalidDiskUsage { .. } => "metrics.max_disk_usage_per_url",
            Self::InvalidLabelName { .. } | Self::InvalidLabelValue { .. } => {
                "metrics.external_labels"
            }
        };
        Some(field.to_owned())
    }
}

/// A choice that is valid and probably not what the operator meant.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Warning {
    ClosedNonLoopback {
        field: &'static str,
    },
    AnnouncedOnLoopback,
    /// specs/ldk-server-fork.md: the opening fee stays under 2% of every payment it quotes.
    Lsps2FeeReachesTwoPercent {
        opening_fee_ppm: u32,
        min_opening_fee_msat: i64,
        min_payment_size_msat: i64,
    },
    Lsps2SmallMinPayment {
        min_payment_size_msat: i64,
    },
    Lsps2ZeroSpliceDepth,
    PeerCapacityBelowCommonMin {
        node_id: String,
        capacity_sats: u64,
    },
}

impl fmt::Display for Warning {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ClosedNonLoopback { field } => write!(
                f,
                "{field} listens beyond loopback with no firewall_interfaces: the port stays closed until opened"
            ),
            Self::AnnouncedOnLoopback => f.write_str(
                "node.announcement_addresses is set while node.bind_address is loopback: peers cannot connect unless that address is forwarded to the node",
            ),
            Self::Lsps2FeeReachesTwoPercent {
                opening_fee_ppm,
                min_opening_fee_msat,
                min_payment_size_msat,
            } => write!(
                f,
                "lsps2 opening fee reaches 2% of a payment (opening_fee_ppm {opening_fee_ppm}, min_opening_fee_msat {min_opening_fee_msat}, min_payment_size_msat {min_payment_size_msat}): clients limiting the fee to 2% refuse the quote"
            ),
            Self::Lsps2SmallMinPayment {
                min_payment_size_msat,
            } => write!(
                f,
                "lsps2.min_payment_size_msat {min_payment_size_msat} is below 1000000: rounding can take the fee to 2% of the payment"
            ),
            Self::Lsps2ZeroSpliceDepth => f.write_str(
                "lsps2.inbound_splice_min_depth = 0: the client cannot fee-bump its own splices",
            ),
            Self::PeerCapacityBelowCommonMin {
                node_id,
                capacity_sats,
            } => write!(
                f,
                "peer {node_id}: capacity_sats {capacity_sats} is below {COMMON_MIN_CHANNEL_SATS}, LND's default minimum channel: it may refuse the channel"
            ),
        }
    }
}

impl Warning {
    pub fn code(&self) -> &'static str {
        match self {
            Self::ClosedNonLoopback { .. } => "closed_non_loopback",
            Self::AnnouncedOnLoopback => "announced_on_loopback",
            Self::Lsps2FeeReachesTwoPercent { .. } => "lsps2_fee_reaches_two_percent",
            Self::Lsps2SmallMinPayment { .. } => "lsps2_small_min_payment",
            Self::Lsps2ZeroSpliceDepth => "lsps2_zero_splice_depth",
            Self::PeerCapacityBelowCommonMin { .. } => "peer_capacity_below_common_min",
        }
    }
}

type Errors = Vec<ValidationError>;

pub fn validate(d: &Deployment) -> Errors {
    let mut e = Errors::new();
    if d.network == Network::Mainnet && d.profile.kind() != ProfileKind::WalletBackend {
        e.push(ValidationError::MainnetUnsupported {
            profile: d.profile.kind(),
        });
    }
    if let Some(h) = &d.host.hostname
        && !is_dns_label(h)
    {
        e.push(ValidationError::InvalidHostname { value: h.clone() });
    }
    bitcoind(&d.bitcoind, &mut e);
    match &d.profile {
        ProfileConfig::PrivateNode(n) => listener(&n.listener, &mut e),
        ProfileConfig::RoutingNode(n) => {
            alias(&n.alias, &mut e);
            announcements(n.announcement_addresses.as_deref(), &mut e);
            listener(&n.listener, &mut e);
        }
        ProfileConfig::WalletBackend(stack) => wallet_stack(d, stack, &mut e),
        ProfileConfig::FullLsp(full) => {
            if let Some(a) = &full.alias {
                alias(a, &mut e);
            } else if full
                .announcement_addresses
                .as_ref()
                .is_some_and(|a| !a.is_empty())
            {
                e.push(ValidationError::AnnouncementRequiresAlias);
            }
            announcements(full.announcement_addresses.as_deref(), &mut e);
            listener(&full.listener, &mut e);
            lsps2(&full.lsps2, &mut e);
            wallet_stack(d, &full.stack, &mut e);
        }
    }
    peers(&d.profile, &mut e);
    if let Some(m) = &d.metrics {
        metrics(m, &mut e);
    }
    e
}

fn metrics(m: &MetricsConfig, e: &mut Errors) {
    if let Some(url) = &m.remote_write_url {
        if !is_remote_write_url(url) {
            e.push(ValidationError::InvalidRemoteWriteUrl);
        }
    } else {
        for (field, set) in [
            (
                "metrics.remote_write_bearer_token_file",
                m.remote_write_bearer_token_file.is_some(),
            ),
            ("metrics.scrape_interval", m.scrape_interval.is_some()),
            (
                "metrics.max_disk_usage_per_url",
                m.max_disk_usage_per_url.is_some(),
            ),
            ("metrics.external_labels", !m.external_labels.is_empty()),
        ] {
            if set {
                e.push(ValidationError::MetricsRequiresRemoteWrite { field });
            }
        }
    }
    if let Some(path) = &m.remote_write_bearer_token_file {
        secret("metrics.remote_write_bearer_token_file", path, e);
    }
    if let Some(v) = &m.scrape_interval
        && !is_quantity(v, &["s", "m", "h"])
    {
        e.push(ValidationError::InvalidScrapeInterval { value: v.clone() });
    }
    if let Some(v) = &m.max_disk_usage_per_url
        && !is_quantity(v, &["KB", "MB", "GB", "TB", "KiB", "MiB", "GiB", "TiB"])
    {
        e.push(ValidationError::InvalidDiskUsage { value: v.clone() });
    }
    for (name, value) in &m.external_labels {
        // The module's parser refuses every key starting with '_'.
        if !name.starts_with(|c: char| c.is_ascii_alphabetic())
            || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
        {
            e.push(ValidationError::InvalidLabelName { name: name.clone() });
        }
        if value.contains(|c: char| c.is_ascii_control()) {
            e.push(ValidationError::InvalidLabelValue { name: name.clone() });
        }
    }
}

/// nix/metrics/module.nix `remoteWrite.url`.
fn is_remote_write_url(url: &str) -> bool {
    let Some(rest) = url
        .strip_prefix("http://")
        .or_else(|| url.strip_prefix("https://"))
    else {
        return false;
    };
    let (authority, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
    let split = |c: char| is_posix_space(c) || c == ',';
    !authority.is_empty()
        && !authority.contains(split)
        && !authority.contains('@')
        && !path.contains(split)
}

/// `[1-9][0-9]*` and one of `units`.
fn is_quantity(s: &str, units: &[&str]) -> bool {
    let (number, unit) = s.split_at(s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len()));
    !number.is_empty() && !number.starts_with('0') && units.contains(&unit)
}

/// The bounds nix/deployment/schema.nix types a peer's sat amounts with.
const MIN_PEER_SATS: u64 = 1000;
const MAX_PEER_SATS: u64 = 100_000_000_000;

/// LND's default `minchansize` (v0.19.3-beta funding/manager.go `MinChanFundingSize`).
const COMMON_MIN_CHANNEL_SATS: u64 = 20_000;

fn peers(profile: &ProfileConfig, e: &mut Errors) {
    let unannounced = match profile {
        ProfileConfig::PrivateNode(_) => true,
        ProfileConfig::FullLsp(full) => full.alias.is_none(),
        ProfileConfig::RoutingNode(_) | ProfileConfig::WalletBackend(_) => false,
    };
    let (mut seen, mut repeated) = (Vec::new(), Vec::new());
    for p in profile.peers() {
        let node_id = p.node_id().to_owned();
        if !is_peer_uri(&p.uri) {
            e.push(ValidationError::InvalidPeerUri {
                value: p.uri.clone(),
            });
        }
        for (field, value) in [
            ("peers.capacity_sats", Some(p.capacity_sats)),
            ("peers.min_channel_sats", p.min_channel_sats),
        ] {
            if let Some(value) = value
                && !(MIN_PEER_SATS..=MAX_PEER_SATS).contains(&value)
            {
                e.push(ValidationError::InvalidPeerSats {
                    field,
                    value,
                    min: MIN_PEER_SATS,
                });
            }
        }
        if !seen.contains(&node_id) {
            seen.push(node_id.clone());
        } else if !repeated.contains(&node_id) {
            repeated.push(node_id.clone());
            e.push(ValidationError::DuplicatePeer {
                node_id: node_id.clone(),
            });
        }
        if let Some(min_channel_sats) = p.min_channel_sats
            && p.capacity_sats < min_channel_sats
        {
            e.push(ValidationError::PeerCapacityBelowMinimum {
                node_id: node_id.clone(),
                capacity_sats: p.capacity_sats,
                min_channel_sats,
            });
        }
        if p.announce == Some(true) && unannounced {
            e.push(ValidationError::PeerAnnounceUnannouncedNode {
                node_id,
                profile: profile.kind(),
            });
        }
    }
}

pub fn warnings(d: &Deployment) -> Vec<Warning> {
    let listener = match &d.profile {
        ProfileConfig::PrivateNode(n) => Some(&n.listener),
        ProfileConfig::RoutingNode(n) => Some(&n.listener),
        ProfileConfig::FullLsp(f) => Some(&f.listener),
        ProfileConfig::WalletBackend(_) => None,
    };
    let mut w = Vec::new();
    let announced = match &d.profile {
        ProfileConfig::RoutingNode(n) => n.announcement_addresses.as_ref(),
        ProfileConfig::FullLsp(f) => f.announcement_addresses.as_ref(),
        ProfileConfig::PrivateNode(_) | ProfileConfig::WalletBackend(_) => None,
    };
    if announced.is_some_and(|a| !a.is_empty())
        && listener.is_some_and(|l| l.bind_address.as_deref().is_none_or(is_loopback))
    {
        w.push(Warning::AnnouncedOnLoopback);
    }
    if let ProfileConfig::FullLsp(f) = &d.profile {
        lsps2_warnings(&f.lsps2, &mut w);
    }
    // As nix/bitcoind/module.nix `bindsBeyondLoopback`: no bind is every interface.
    if let Some(p2p) = &d.bitcoind.p2p
        && p2p.listen == Some(true)
        && p2p
            .bind
            .as_ref()
            .is_none_or(|b| b.is_empty() || b.iter().any(|a| !is_loopback(a)))
        && is_empty(&p2p.firewall_interfaces)
    {
        w.push(Warning::ClosedNonLoopback {
            field: "bitcoind.p2p",
        });
    }
    if let Some(l) = listener
        && l.bind_address.as_deref().is_some_and(|a| !is_loopback(a))
        && is_empty(&l.firewall_interfaces)
    {
        w.push(Warning::ClosedNonLoopback {
            field: "node.bind_address",
        });
    }
    if let Some(p) = d.profile.wallet_stack().and_then(|s| s.proxy.as_ref())
        && p.bind_addresses
            .as_ref()
            .is_some_and(|b| b.iter().any(|a| !is_loopback(a)))
        && is_empty(&p.firewall_interfaces)
    {
        w.push(Warning::ClosedNonLoopback {
            field: "proxy.bind_addresses",
        });
    }
    for p in d.profile.peers() {
        if p.capacity_sats < COMMON_MIN_CHANNEL_SATS {
            w.push(Warning::PeerCapacityBelowCommonMin {
                node_id: p.node_id().to_owned(),
                capacity_sats: p.capacity_sats,
            });
        }
    }
    w
}

fn lsps2_warnings(l: &Lsps2Config, w: &mut Vec<Warning>) {
    let minimum_reaches = l.min_opening_fee_msat > 0
        && i128::from(l.min_opening_fee_msat) * 50 >= i128::from(l.min_payment_size_msat);
    if l.opening_fee_ppm >= 20_000 || minimum_reaches {
        w.push(Warning::Lsps2FeeReachesTwoPercent {
            opening_fee_ppm: l.opening_fee_ppm,
            min_opening_fee_msat: l.min_opening_fee_msat,
            min_payment_size_msat: l.min_payment_size_msat,
        });
    }
    if l.min_payment_size_msat < 1_000_000 {
        w.push(Warning::Lsps2SmallMinPayment {
            min_payment_size_msat: l.min_payment_size_msat,
        });
    }
    if l.inbound_splice_min_depth == Some(0) {
        w.push(Warning::Lsps2ZeroSpliceDepth);
    }
}

fn is_empty(list: &Option<Vec<String>>) -> bool {
    list.as_ref().is_none_or(Vec::is_empty)
}

fn bitcoind(b: &BitcoindConfig, e: &mut Errors) {
    if let Some(v) = b.db_cache
        && !(4..=16384).contains(&v)
    {
        e.push(ValidationError::InvalidDbCache { value: v });
    }
    let Some(p2p) = &b.p2p else { return };
    if p2p.port == Some(0) {
        e.push(ValidationError::InvalidP2pPort { value: 0 });
    }
    interfaces(
        "bitcoind.p2p.firewall_interfaces",
        &p2p.firewall_interfaces,
        e,
    );
    if let Some(bind) = &p2p.bind {
        ip_list("bitcoind.p2p.bind", bind, e);
    }
    let opens = !is_empty(&p2p.firewall_interfaces);
    if p2p.listen != Some(true) {
        if !is_empty(&p2p.bind) {
            e.push(ValidationError::BitcoindP2pRequiresListen {
                field: "bitcoind.p2p.bind",
            });
        }
        if opens {
            e.push(ValidationError::BitcoindP2pRequiresListen {
                field: "bitcoind.p2p.firewall_interfaces",
            });
        }
    }
    if opens
        && p2p
            .bind
            .as_ref()
            .is_some_and(|b| !b.is_empty() && b.iter().all(|a| is_loopback(a)))
    {
        e.push(ValidationError::BitcoindP2pFirewallRequiresNonLoopback);
    }
}

fn alias(value: &str, e: &mut Errors) {
    // Stricter than the module's `.{1,32}`: ldk-server trims an alias, so a blank one announces no name.
    if value.trim().is_empty() || value.len() > 32 || value.contains(['\r', '\n']) {
        e.push(ValidationError::InvalidAlias {
            value: value.to_owned(),
        });
    }
}

fn listener(l: &NodeListener, e: &mut Errors) {
    if let Some(a) = &l.bind_address {
        ip("node.bind_address", a, e);
    }
    interfaces("node.firewall_interfaces", &l.firewall_interfaces, e);
    if !is_empty(&l.firewall_interfaces) && l.bind_address.as_deref().is_none_or(is_loopback) {
        e.push(ValidationError::NodeFirewallRequiresNonLoopback);
    }
}

fn announcements(addresses: Option<&[String]>, e: &mut Errors) {
    let mut dns = 0;
    for a in addresses.unwrap_or_default() {
        match socket_host(a) {
            Some(SocketHost::Dns) => dns += 1,
            Some(SocketHost::Ip | SocketHost::Onion) => {}
            None => e.push(ValidationError::InvalidSocketAddress { value: a.clone() }),
        }
    }
    if dns > 1 {
        e.push(ValidationError::TooManyDnsAnnouncements { count: dns });
    }
}

fn lsps2(l: &Lsps2Config, e: &mut Errors) {
    for (field, value) in [
        ("lsps2.min_opening_fee_msat", l.min_opening_fee_msat),
        ("lsps2.min_payment_size_msat", l.min_payment_size_msat),
        ("lsps2.max_payment_size_msat", l.max_payment_size_msat),
    ] {
        if value < 0 {
            e.push(ValidationError::InvalidMsat { field, value });
        }
    }
    if l.min_payment_size_msat > l.max_payment_size_msat {
        e.push(ValidationError::Lsps2PaymentBounds {
            min_msat: l.min_payment_size_msat,
            max_msat: l.max_payment_size_msat,
        });
    }
    if l.client_trusts_lsp == Some(true)
        && matches!(
            l.existing_client_buys,
            None | Some(ExistingClientBuys::SpliceOrFail)
        )
    {
        e.push(ValidationError::ClientTrustsLspIncompatible {
            existing_client_buys: l.existing_client_buys,
        });
    }
}

fn wallet_stack(d: &Deployment, stack: &WalletStack, e: &mut Errors) {
    let network = d.network;
    let wallet = &stack.wallet;
    if let Some(peers) = &wallet.rgs_peers {
        if peers.is_empty() {
            e.push(ValidationError::EmptyList {
                field: "wallet_backend.rgs.peers",
            });
        }
        for p in peers.iter().filter(|p| !is_peer_uri(p)) {
            e.push(ValidationError::InvalidRgsPeer { value: p.clone() });
        }
    }
    if network == Network::Testnet4 {
        if wallet.rgs_enable == Some(true) {
            e.push(ValidationError::RgsUnsupportedOnTestnet4 {
                field: "wallet_backend.rgs.enable = true",
            });
        }
        if wallet.rgs_peers.is_some() {
            e.push(ValidationError::RgsUnsupportedOnTestnet4 {
                field: "wallet_backend.rgs.peers",
            });
        }
    } else if wallet.rgs_peers.is_some() && !wallet.rgs_on(network) {
        e.push(ValidationError::RgsPeersWhileRgsOff);
    } else if wallet.rgs_peers.is_none()
        && wallet.rgs_on(network)
        && matches!(network, Network::Regtest | Network::Signet)
    {
        e.push(ValidationError::RgsPeersRequiredOnNetwork { network });
    }
    match &stack.backup {
        None => {
            if network == Network::Mainnet && d.profile.kind() == ProfileKind::WalletBackend {
                e.push(ValidationError::MainnetBackupRequired);
            }
        }
        Some(BackupConfig::Posix {
            directory,
            encryption_passphrase_file,
        }) => {
            posix_directory(d, stack, directory, e);
            if let Some(p) = encryption_passphrase_file {
                secret("backup.encryption.passphrase_file", p, e);
            }
        }
        Some(BackupConfig::S3(s3)) => s3_backup(s3, e),
        Some(BackupConfig::AcknowledgedNone) => {}
    }
    if let Some(proxy) = &stack.proxy {
        self::proxy(d.network, wallet, proxy, e);
    }
}

/// The state directories of the services this deployment runs (nix/*/module.nix).
fn state_directories(d: &Deployment, stack: &WalletStack) -> Vec<String> {
    let net = d.network;
    let dynamic = |unit: String| {
        [
            format!("/var/lib/{unit}"),
            format!("/var/lib/private/{unit}"),
        ]
    };
    let mut dirs = vec![
        format!("/var/lib/bitcoind-{net}"),
        format!("/var/lib/vss-{net}-postgresql"),
    ];
    dirs.extend(dynamic(format!("esplora-{net}")));
    if stack.wallet.fulcrum_enable {
        dirs.extend(dynamic(format!("fulcrum-{net}")));
    }
    if stack.wallet.rgs_on(net) {
        dirs.push(format!("/var/lib/rgs-{net}"));
        dirs.push(format!("/var/lib/rgs-{net}-postgresql"));
    }
    if d.profile.kind() == ProfileKind::FullLsp {
        dirs.push(format!("/var/lib/ldk-server-{net}"));
        dirs.extend(dynamic(format!("ldk-server-{net}-rpc-password")));
    }
    if d.metrics
        .as_ref()
        .is_some_and(|m| m.remote_write_url.is_some())
    {
        dirs.extend(dynamic("tender-stack-vmagent".to_owned()));
    }
    dirs
}

fn posix_directory(d: &Deployment, stack: &WalletStack, directory: &str, e: &mut Errors) {
    if !is_directory_path(directory) {
        e.push(ValidationError::InvalidDirectoryPath {
            field: "backup.directory",
            value: directory.to_owned(),
        });
        return;
    }
    let mut clusters = vec!["vss"];
    if stack.wallet.rgs_on(d.network) {
        clusters.push("rgs");
    }
    let mut forbidden: Vec<String> = ["/tmp", "/var/tmp", "/run"].map(String::from).into();
    forbidden.extend(state_directories(d, stack));
    for cluster in clusters {
        let repository = format!("{directory}/{cluster}-{}-postgresql", d.network);
        if let Some(overlapped) = forbidden.iter().find(|f| overlaps(&repository, f)) {
            e.push(ValidationError::BackupDirForbidden {
                path: directory.to_owned(),
                repository,
                overlaps: overlapped.clone(),
            });
            return;
        }
    }
}

fn s3_backup(s3: &S3Backup, e: &mut Errors) {
    secret("backup.encryption.passphrase_file", &s3.passphrase_file, e);
    secret("backup.s3.key_file", &s3.key_file, e);
    secret("backup.s3.secret_key_file", &s3.secret_key_file, e);
    if !is_bucket(&s3.bucket) {
        e.push(ValidationError::InvalidS3Bucket {
            value: s3.bucket.clone(),
        });
    }
    let endpoint = s3_endpoint(&s3.endpoint);
    if endpoint.is_none() {
        e.push(ValidationError::InvalidS3Endpoint {
            value: s3.endpoint.clone(),
        });
    }
    if s3.region.is_empty()
        || !s3
            .region
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    {
        e.push(ValidationError::InvalidS3Region {
            value: s3.region.clone(),
        });
    }
    if !is_path_prefix(&s3.path_prefix) {
        e.push(ValidationError::InvalidS3PathPrefix {
            value: s3.path_prefix.clone(),
        });
    }
    if s3.uri_style == S3UriStyle::Host {
        if endpoint == Some(S3Endpoint::Ip) {
            e.push(ValidationError::S3HostStyleConflict {
                reason: S3HostStyleReason::IpEndpoint,
            });
        }
        if s3.bucket.contains('.') {
            e.push(ValidationError::S3HostStyleConflict {
                reason: S3HostStyleReason::DottedBucket,
            });
        }
    }
}

fn proxy(network: Network, wallet: &WalletBackendConfig, p: &ProxyConfig, e: &mut Errors) {
    if let Some(bind) = &p.bind_addresses {
        ip_list("proxy.bind_addresses", bind, e);
    }
    interfaces("proxy.firewall_interfaces", &p.firewall_interfaces, e);
    let reachable = p
        .bind_addresses
        .as_ref()
        .is_some_and(|b| b.iter().any(|a| !is_loopback(a)));
    if !is_empty(&p.firewall_interfaces) && !reachable {
        e.push(ValidationError::ProxyFirewallRequiresNonLoopback);
    }
    match &p.tls {
        ProxyTls::Acme {
            email,
            accept_terms,
            dns_provider,
            environment_file,
        } => {
            match email {
                None => e.push(ValidationError::ProxyAcmeEmailRequired),
                Some(v) if v.trim().is_empty() => non_empty("proxy.acme.email", v, e),
                Some(v) if !is_email(v) => {
                    e.push(ValidationError::InvalidAcmeEmail { value: v.clone() });
                }
                Some(_) => {}
            }
            if !accept_terms {
                e.push(ValidationError::ProxyAcmeRequiresAcceptTerms);
            }
            if let Some(v) = dns_provider
                && !is_token(v)
            {
                e.push(ValidationError::InvalidDnsProvider { value: v.clone() });
            }
            if let Some(f) = environment_file {
                secret("proxy.acme.environment_file", f, e);
                if dns_provider.is_none() {
                    e.push(ValidationError::ProxyAcmeEnvRequiresDnsProvider);
                }
            }
            if dns_provider.is_none() {
                if !reachable {
                    e.push(ValidationError::ProxyHttp01RequiresNonLoopback);
                }
                if p.http_redirect == Some(false) {
                    e.push(ValidationError::ProxyHttp01RequiresHttpRedirect);
                }
            }
        }
        ProxyTls::Manual => {}
    }
    if p.vhosts().next().is_none() {
        e.push(ValidationError::ProxyNoVhosts);
    }
    let mut domains: Vec<String> = Vec::new();
    for (kind, v) in p.vhosts() {
        let (domain_field, cert_field, key_field) = match kind {
            VhostKind::Vss => (
                "proxy.vss.domain",
                "proxy.vss.ssl_certificate",
                "proxy.vss.ssl_certificate_key",
            ),
            VhostKind::Esplora => (
                "proxy.esplora.domain",
                "proxy.esplora.ssl_certificate",
                "proxy.esplora.ssl_certificate_key",
            ),
            VhostKind::Rgs => (
                "proxy.rgs.domain",
                "proxy.rgs.ssl_certificate",
                "proxy.rgs.ssl_certificate_key",
            ),
        };
        if !is_dns_hostname(&v.domain) {
            e.push(ValidationError::InvalidDnsHostname {
                field: domain_field,
                value: v.domain.clone(),
            });
        } else if matches!(p.tls, ProxyTls::Acme { .. }) && !v.domain.contains('.') {
            e.push(ValidationError::AcmeDomainSingleLabel {
                field: domain_field,
                value: v.domain.clone(),
            });
        }
        let lower = v.domain.to_ascii_lowercase();
        if domains.contains(&lower) {
            e.push(ValidationError::ProxyDuplicateDomain { domain: lower });
        } else {
            domains.push(lower);
        }
        for (field, path) in [
            (cert_field, &v.ssl_certificate),
            (key_field, &v.ssl_certificate_key),
        ] {
            if let Some(path) = path {
                secret(field, path, e);
            }
        }
        match p.tls {
            ProxyTls::Manual if v.ssl_certificate.is_none() || v.ssl_certificate_key.is_none() => {
                e.push(ValidationError::ProxyManualRequiresCerts { vhost: kind });
            }
            ProxyTls::Acme { .. }
                if v.ssl_certificate.is_some() || v.ssl_certificate_key.is_some() =>
            {
                e.push(ValidationError::ProxyAcmeForbidsManualCerts { vhost: kind });
            }
            _ => {}
        }
    }
    if let Some(v) = &p.vss
        && let Some(size) = v.max_request_body_size
        && !(1..=1_073_741_824).contains(&size)
    {
        e.push(ValidationError::InvalidMaxRequestBodySize { value: size });
    }
    if p.rgs.is_some() {
        if network == Network::Testnet4 {
            e.push(ValidationError::ProxyRgsUnsupportedOnTestnet4);
        } else if !wallet.rgs_on(network) {
            e.push(ValidationError::ProxyRgsWhileRgsOff);
        }
    }
}

fn non_empty(field: &'static str, value: &str, e: &mut Errors) {
    if value.trim().is_empty() {
        e.push(ValidationError::InvalidNonEmptyStr { field });
    }
}

/// nix/deployment/schema.nix `dns_provider`.
fn is_token(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

/// nix/deployment/schema.nix `email`, refusing Unicode spaces too.
fn is_email(s: &str) -> bool {
    !s.contains(char::is_whitespace)
        && s.split_once('@').is_some_and(|(local, domain)| {
            !local.is_empty() && domain.contains('.') && is_dns_hostname(domain)
        })
}

/// IFNAMSIZ (include/uapi/linux/if.h) leaves 15 bytes for the name.
fn is_interface(s: &str) -> bool {
    (1..=15).contains(&s.len())
        && is_token(s)
        && !matches!(s, "." | "..")
        && parse_ipv4(s).is_none()
}

fn interfaces(field: &'static str, values: &Option<Vec<String>>, e: &mut Errors) {
    for v in values.iter().flatten().filter(|v| !is_interface(v)) {
        e.push(ValidationError::InvalidInterface {
            field,
            value: v.clone(),
        });
    }
}

fn secret(field: &'static str, path: &str, e: &mut Errors) {
    let reason = if !path.starts_with('/') {
        SecretPathReason::NotAbsolute
    } else if path.contains('%') {
        SecretPathReason::Percent
    } else if path.contains(['\r', '\n', '\0']) {
        SecretPathReason::ControlCharacter
    } else if overlaps_store(path) {
        SecretPathReason::InNixStore
    } else {
        return;
    };
    e.push(ValidationError::InvalidSecretPath { field, reason });
}

fn normalize(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for segment in path.split('/') {
        match segment {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            s => parts.push(s),
        }
    }
    format!("/{}", parts.join("/"))
}

fn overlaps_store(path: &str) -> bool {
    let p = normalize(path);
    p == "/nix/store" || p.starts_with("/nix/store/")
}

/// Either path holds the other, as nix/backups.nix `overlaps` has it.
fn overlaps(a: &str, b: &str) -> bool {
    let (a, b) = (normalize(a), normalize(b));
    a == "/"
        || b == "/"
        || format!("{b}/").starts_with(&format!("{a}/"))
        || format!("{a}/").starts_with(&format!("{b}/"))
}

/// POSIX `[:space:]`, which includes vertical tab, unlike `char::is_ascii_whitespace`.
fn is_posix_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r' | '\x0b' | '\x0c')
}

/// nix/postgresql.nix `directory`.
fn is_directory_path(path: &str) -> bool {
    let forbidden = |c: char| is_posix_space(c) || matches!(c, '%' | '"' | '\'' | '\\');
    path.strip_prefix('/').is_some_and(|rest| {
        rest.split('/')
            .all(|s| !s.is_empty() && !s.starts_with('.') && !s.contains(forbidden))
    })
}

/// nix/deployment/schema.nix `path_prefix`.
fn is_path_prefix(path: &str) -> bool {
    path.strip_prefix('/').is_some_and(|rest| {
        rest.split('/')
            .all(|s| !s.is_empty() && !s.contains(|c| is_posix_space(c) || c == '='))
    })
}

fn is_bucket(b: &str) -> bool {
    let alnum = |c: u8| c.is_ascii_lowercase() || c.is_ascii_digit();
    (3..=63).contains(&b.len())
        && b.bytes().all(|c| alnum(c) || c == b'.' || c == b'-')
        && b.bytes().next().is_some_and(alnum)
        && b.bytes().last().is_some_and(alnum)
}

fn parse_ipv4(s: &str) -> Option<Ipv4Addr> {
    s.parse().ok()
}

/// nix/address.nix `parseIPv6`: no dotted tail and nothing in `::ffff:0:0/96`.
fn parse_ipv6(s: &str) -> Result<Ipv6Addr, IpReason> {
    let address: Ipv6Addr = s.parse().map_err(|_| IpReason::NotAnAddress)?;
    if s.contains('.') {
        Err(IpReason::DottedIpv6)
    } else if address.to_ipv4_mapped().is_some() {
        Err(IpReason::Ipv4Mapped)
    } else {
        Ok(address)
    }
}

fn is_link_local(a: Ipv6Addr) -> bool {
    a.segments()[0] & 0xffc0 == 0xfe80
}

fn ip(field: &'static str, value: &str, e: &mut Errors) {
    if parse_ipv4(value).is_some() {
        return;
    }
    let reason = match parse_ipv6(value) {
        Ok(a) if is_link_local(a) => IpReason::LinkLocal,
        Ok(_) => return,
        Err(reason) => reason,
    };
    e.push(ValidationError::InvalidIp {
        field,
        value: value.to_owned(),
        reason,
    });
}

fn ip_list(field: &'static str, values: &[String], e: &mut Errors) {
    if values.is_empty() {
        e.push(ValidationError::EmptyList { field });
    }
    for v in values {
        ip(field, v, e);
    }
}

pub(crate) fn is_loopback(s: &str) -> bool {
    match parse_ipv4(s) {
        Some(a) => a.is_loopback(),
        None => parse_ipv6(s).is_ok_and(|a| a.is_loopback()),
    }
}

fn is_dns_label(label: &str) -> bool {
    (1..=63).contains(&label.len())
        && label
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        && !label.starts_with('-')
        && !label.ends_with('-')
}

/// nix/address.nix `isDnsHostname`.
fn is_dns_hostname(s: &str) -> bool {
    s.len() <= 253
        && s.split('.').all(is_dns_label)
        && s.rsplit('.')
            .next()
            .is_some_and(|last| !last.bytes().all(|b| b.is_ascii_digit()))
}

/// `[1-9][0-9]{0,4}` up to 65535.
fn is_port(s: &str) -> bool {
    !s.starts_with(['0', '+']) && s.parse::<u16>().is_ok()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SocketHost {
    Ip,
    Onion,
    Dns,
}

/// nix/address.nix `isSocketAddress`.
fn socket_host(s: &str) -> Option<SocketHost> {
    let (host, port) = s.rsplit_once(':')?;
    if !is_port(port) {
        return None;
    }
    if let Some(inner) = host.strip_prefix('[').and_then(|h| h.strip_suffix(']')) {
        return parse_ipv6(inner)
            .ok()
            .filter(|a| !is_link_local(*a))
            .map(|_| SocketHost::Ip);
    }
    if host.contains(':') {
        None
    } else if parse_ipv4(host).is_some() {
        Some(SocketHost::Ip)
    } else if host.to_ascii_lowercase().ends_with(".onion") {
        // A v2 or mistyped onion is also a well-formed DNS name, so it stops here.
        host.strip_suffix(".onion")
            .filter(|key| {
                key.len() == 56
                    && key
                        .bytes()
                        .all(|b| b.is_ascii_alphabetic() || (b'2'..=b'7').contains(&b))
            })
            .map(|_| SocketHost::Onion)
    } else {
        is_dns_hostname(host).then_some(SocketHost::Dns)
    }
}

/// nix/address.nix `peerUriType`, which is stricter than nix/rgs/module.nix `peers`.
fn is_peer_uri(s: &str) -> bool {
    let Some((id, address)) = s.split_once('@') else {
        return false;
    };
    id.len() == 66
        && (id.starts_with("02") || id.starts_with("03"))
        && id.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        && socket_host(address).is_some()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum S3Endpoint {
    Ip,
    Dns,
}

/// nix/postgresql.nix `isValidS3Endpoint`.
fn s3_endpoint(s: &str) -> Option<S3Endpoint> {
    let rest = s.strip_prefix("https://").unwrap_or(s);
    if rest.contains("://") {
        return None;
    }
    let (host, port, bracketed) = if let Some(after) = rest.strip_prefix('[') {
        let (host, tail) = after.split_once(']')?;
        let port = match tail {
            "" => None,
            _ => Some(tail.strip_prefix(':')?),
        };
        (host, port, true)
    } else {
        match rest.split_once(':') {
            Some((host, port)) => (host, Some(port), false),
            None => (rest, None, false),
        }
    };
    if port.is_some_and(|p| !is_port(p)) {
        return None;
    }
    if bracketed {
        parse_ipv6(host).ok().map(|_| S3Endpoint::Ip)
    } else if host.contains(|c| matches!(c, '/' | '?' | '#' | '=') || is_posix_space(c)) {
        None
    } else if parse_ipv4(host).is_some() {
        Some(S3Endpoint::Ip)
    } else {
        is_dns_hostname(host).then_some(S3Endpoint::Dns)
    }
}

#[cfg(test)]
mod tests;
