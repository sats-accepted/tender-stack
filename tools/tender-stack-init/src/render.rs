//! Spec: specs/deployment-and-bootstrap.md: a `Deployment` as TOML 1.0, the same bytes for the same value.

use std::fmt::Write as _;

use crate::model::*;

pub fn render(d: &Deployment) -> String {
    let mut out = Toml(String::from(
        "# Written by tender-stack init (specs/deployment-and-bootstrap.md). Secrets are named by file path, never written here.\n\
         schema_version = 1\n",
    ));
    out.string("profile", d.profile.kind().as_str());
    out.string("network", d.network.as_str());

    out.table("host");
    out.value("hardened", d.host.hardened);
    out.optional_string("hostname", d.host.hostname.as_deref());
    out.unset_if(d.host.hostname.is_none(), "hostname", "\"node\"", "example");

    bitcoind(&mut out, d);
    match &d.profile {
        ProfileConfig::PrivateNode(n) => node(&mut out, d.network, NodeKeys::Private, &n.listener),
        ProfileConfig::RoutingNode(n) => node(
            &mut out,
            d.network,
            NodeKeys::Routing {
                alias: &n.alias,
                announce: n.announcement_addresses.as_deref(),
            },
            &n.listener,
        ),
        ProfileConfig::WalletBackend(stack) => wallet_stack(&mut out, d.network, stack),
        ProfileConfig::FullLsp(full) => {
            node(
                &mut out,
                d.network,
                NodeKeys::Full {
                    alias: full.alias.as_deref(),
                    announce: full.announcement_addresses.as_deref(),
                },
                &full.listener,
            );
            lsps2(&mut out, &full.lsps2);
            wallet_stack(&mut out, d.network, &full.stack);
        }
    }
    metrics(&mut out, d.metrics.as_ref());
    peers(&mut out, d);
    out.0
}

struct Toml(String);

impl Toml {
    fn table(&mut self, name: &str) {
        let _ = write!(self.0, "\n[{name}]\n");
    }

    fn table_if(&mut self, set: bool, name: &str, hint: &str) {
        if set {
            self.table(name);
        } else {
            self.unset_table(name, hint);
        }
    }

    fn unset_table(&mut self, name: &str, hint: &str) {
        let _ = write!(self.0, "\n# [{name}]  # {hint}\n");
    }

    /// `value` is already TOML: uncommenting the line must leave a valid one.
    fn unset(&mut self, key: &str, value: impl std::fmt::Display, hint: &str) {
        let _ = writeln!(self.0, "# {key} = {value}  # {hint}");
    }

    fn unset_if(&mut self, unset: bool, key: &str, value: impl std::fmt::Display, hint: &str) {
        if unset {
            self.unset(key, value, hint);
        }
    }

    /// For booleans and integers, whose `Display` is their TOML form.
    fn value(&mut self, key: &str, value: impl std::fmt::Display) {
        let _ = writeln!(self.0, "{key} = {value}");
    }

    fn optional(&mut self, key: &str, value: Option<impl std::fmt::Display>) {
        if let Some(v) = value {
            self.value(key, v);
        }
    }

    fn trail(&mut self, hint: &str) {
        self.0.pop();
        let _ = writeln!(self.0, "  # {hint}");
    }

    fn string(&mut self, key: &str, value: &str) {
        self.value(key, quote(value));
    }

    fn optional_string(&mut self, key: &str, value: Option<&str>) {
        if let Some(v) = value {
            self.string(key, v);
        }
    }

    fn optional_list(&mut self, key: &str, values: Option<&[String]>) {
        if let Some(values) = values {
            let items: Vec<String> = values.iter().map(|v| quote(v)).collect();
            self.value(key, format_args!("[{}]", items.join(", ")));
        }
    }
}

/// A TOML 1.0 basic string, which has no `\e` or `\x` escape.
fn quote(value: &str) -> String {
    let mut out = String::from('"');
    for c in value.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\u{c}' => out.push_str("\\f"),
            '\r' => out.push_str("\\r"),
            '\0'..='\u{1f}' | '\u{7f}' => {
                let _ = write!(out, "\\u{:04X}", u32::from(c));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn bitcoind(out: &mut Toml, d: &Deployment) {
    let b = &d.bitcoind;
    let fulcrum = d
        .profile
        .wallet_stack()
        .is_some_and(|s| s.wallet.fulcrum_enable);
    out.table_if(
        b.txindex.is_some() || b.db_cache.is_some(),
        "bitcoind",
        "Bitcoin Core",
    );
    out.optional("txindex", b.txindex);
    out.unset_if(
        b.txindex.is_none(),
        "txindex",
        fulcrum,
        if fulcrum {
            "default with Fulcrum"
        } else {
            "default"
        },
    );
    out.optional("db_cache", b.db_cache);
    out.unset_if(
        b.db_cache.is_none(),
        "db_cache",
        4096,
        "example, MiB; default is Bitcoin Core's",
    );

    let unset = BitcoindP2pConfig::default();
    let p2p = b.p2p.as_ref().unwrap_or(&unset);
    out.table_if(
        b.p2p.is_some(),
        "bitcoind.p2p",
        "inbound peers; listen = true without bind listens on every interface",
    );
    out.optional("listen", p2p.listen);
    if p2p.listen == Some(true) && p2p.bind.is_none() {
        out.trail("without bind, Bitcoin Core listens on every interface");
    }
    out.unset_if(p2p.listen.is_none(), "listen", false, "default");
    out.optional("port", p2p.port);
    out.unset_if(
        p2p.port.is_none(),
        "port",
        d.network.bitcoind_p2p_port(),
        "default",
    );
    out.optional_list("bind", p2p.bind.as_deref());
    out.unset_if(
        p2p.bind.is_none(),
        "bind",
        "[\"127.0.0.1\"]",
        "example; default is every interface",
    );
    out.optional_list("firewall_interfaces", p2p.firewall_interfaces.as_deref());
    out.unset_if(
        p2p.firewall_interfaces.is_none(),
        "firewall_interfaces",
        "[\"eth0\"]",
        "example; default none",
    );
}

/// The `[node]` keys that differ by profile.
enum NodeKeys<'a> {
    Private,
    Routing {
        alias: &'a str,
        announce: Option<&'a [String]>,
    },
    Full {
        alias: Option<&'a str>,
        announce: Option<&'a [String]>,
    },
}

fn node(out: &mut Toml, network: Network, keys: NodeKeys, l: &NodeListener) {
    let listener_set = *l != NodeListener::default();
    let set = match keys {
        NodeKeys::Private => listener_set,
        NodeKeys::Routing { .. } => true,
        NodeKeys::Full { alias, announce } => listener_set || alias.is_some() || announce.is_some(),
    };
    out.table_if(set, "node", "the Lightning node");
    match keys {
        NodeKeys::Private => {}
        NodeKeys::Routing { alias, announce } => {
            out.string("alias", alias);
            announcement_addresses(out, network, announce);
        }
        NodeKeys::Full { alias, announce } => {
            out.optional_string("alias", alias);
            out.unset_if(
                alias.is_none(),
                "alias",
                "\"my-node\"",
                "example; default none",
            );
            announcement_addresses(out, network, announce);
        }
    }
    out.optional_string("bind_address", l.bind_address.as_deref());
    out.unset_if(
        l.bind_address.is_none(),
        "bind_address",
        "\"127.0.0.1\"",
        "default",
    );
    out.optional_list("firewall_interfaces", l.firewall_interfaces.as_deref());
    out.unset_if(
        l.firewall_interfaces.is_none(),
        "firewall_interfaces",
        "[\"eth0\"]",
        "example; default none",
    );
    out.optional_string("log_level", l.log_level.map(LogLevel::as_str));
    out.unset_if(l.log_level.is_none(), "log_level", "\"Info\"", "default");
}

fn announcement_addresses(out: &mut Toml, network: Network, announce: Option<&[String]>) {
    out.optional_list("announcement_addresses", announce);
    if let (None, Some(port)) = (announce, network.node_p2p_port()) {
        out.unset(
            "announcement_addresses",
            format_args!("[\"203.0.113.10:{port}\"]"),
            "example; default none",
        );
    }
}

fn metrics(out: &mut Toml, metrics: Option<&MetricsConfig>) {
    let Some(m) = metrics else {
        out.unset_table("metrics", "example; Prometheus node_exporter on loopback");
        out.unset("node_exporter_port", 9100, "default");
        out.unset(
            "remote_write_url",
            "\"https://metrics.example.com/api/v1/write\"",
            "example; pushes with vmagent",
        );
        return;
    };
    out.table("metrics");
    out.optional("node_exporter_port", m.node_exporter_port);
    out.optional_string("remote_write_url", m.remote_write_url.as_deref());
    out.optional_string(
        "remote_write_bearer_token_file",
        m.remote_write_bearer_token_file.as_deref(),
    );
    out.optional_string("scrape_interval", m.scrape_interval.as_deref());
    out.optional_string(
        "max_disk_usage_per_url",
        m.max_disk_usage_per_url.as_deref(),
    );
    if !m.external_labels.is_empty() {
        out.table("metrics.external_labels");
        // `validate` holds a name to a TOML bare key.
        for (name, value) in &m.external_labels {
            out.string(name, value);
        }
    }
}

/// Last, so that no key of another table can follow a `[[peers]]` header.
fn peers(out: &mut Toml, d: &Deployment) {
    for p in d.profile.peers() {
        out.table("[peers]");
        out.string("uri", &p.uri);
        out.value("capacity_sats", p.capacity_sats);
        out.optional("announce", p.announce);
        out.optional("min_channel_sats", p.min_channel_sats);
    }
    let node = d.profile.kind() != ProfileKind::WalletBackend;
    if let Some(port) = d.network.node_p2p_port()
        && node
        && d.profile.peers().is_empty()
    {
        out.unset_table("[peers]", "example; a channel to open");
        out.unset(
            "uri",
            format_args!("\"<node id>@203.0.113.10:{port}\""),
            "example",
        );
        out.unset("capacity_sats", 100_000, "example");
    }
}

fn lsps2(out: &mut Toml, l: &Lsps2Config) {
    out.table("lsps2");
    out.value("advertise_service", l.advertise_service);
    out.value("opening_fee_ppm", l.opening_fee_ppm);
    out.value("min_opening_fee_msat", l.min_opening_fee_msat);
    out.value("min_payment_size_msat", l.min_payment_size_msat);
    out.value("max_payment_size_msat", l.max_payment_size_msat);
    out.value("over_provisioning_ppm", l.over_provisioning_ppm);
    out.optional("min_channel_lifetime", l.min_channel_lifetime);
    out.optional("max_client_to_self_delay", l.max_client_to_self_delay);
    out.optional("client_trusts_lsp", l.client_trusts_lsp);
    out.optional("disable_client_reserve", l.disable_client_reserve);
    out.optional_string(
        "existing_client_buys",
        l.existing_client_buys.map(ExistingClientBuys::as_str),
    );
    out.optional("inbound_splice_min_depth", l.inbound_splice_min_depth);
    // The defaults of nix/ldk-server/module.nix with its own LSPS2 package.
    out.unset_if(
        l.min_channel_lifetime.is_none(),
        "min_channel_lifetime",
        4320,
        "default, blocks",
    );
    out.unset_if(
        l.max_client_to_self_delay.is_none(),
        "max_client_to_self_delay",
        1440,
        "default, blocks",
    );
    out.unset_if(
        l.client_trusts_lsp.is_none(),
        "client_trusts_lsp",
        false,
        "default",
    );
    out.unset_if(
        l.disable_client_reserve.is_none(),
        "disable_client_reserve",
        true,
        "default",
    );
    out.unset_if(
        l.existing_client_buys.is_none(),
        "existing_client_buys",
        "\"splice_or_fail\"",
        "default",
    );
    out.unset_if(
        l.inbound_splice_min_depth.is_none(),
        "inbound_splice_min_depth",
        1,
        "default, confirmations",
    );
}

fn wallet_stack(out: &mut Toml, network: Network, stack: &WalletStack) {
    let w = &stack.wallet;
    out.table_if(
        w.fulcrum_enable,
        "wallet_backend.fulcrum",
        "Electrum server",
    );
    if w.fulcrum_enable {
        out.value("enable", true);
    } else {
        out.unset("enable", false, "default");
    }
    if network != Network::Testnet4 {
        rgs(out, network, w);
    }
    match &stack.backup {
        None => unset_backup(out),
        Some(BackupConfig::Posix {
            directory,
            encryption_passphrase_file,
        }) => {
            out.table("backup");
            out.string("type", "posix");
            out.string("directory", directory);
            if let Some(f) = encryption_passphrase_file {
                encryption(out, f);
            }
        }
        Some(BackupConfig::S3(s3)) => {
            out.table("backup");
            out.string("type", "s3");
            encryption(out, &s3.passphrase_file);
            out.table("backup.s3");
            out.string("bucket", &s3.bucket);
            out.string("endpoint", &s3.endpoint);
            out.string("region", &s3.region);
            out.string("key_file", &s3.key_file);
            out.string("secret_key_file", &s3.secret_key_file);
            out.string("uri_style", s3.uri_style.as_str());
            out.string("path_prefix", &s3.path_prefix);
        }
        Some(BackupConfig::AcknowledgedNone) => {
            out.table("backup");
            out.value("acknowledge_no_backup", true);
        }
    }
    match &stack.proxy {
        Some(p) => proxy(out, p),
        None => unset_proxy(out, w.rgs_on(network)),
    }
}

fn rgs(out: &mut Toml, network: Network, w: &WalletBackendConfig) {
    out.table_if(
        w.rgs_enable.is_some() || w.rgs_peers.is_some(),
        "wallet_backend.rgs",
        "rapid gossip sync",
    );
    out.optional("enable", w.rgs_enable);
    let public_peers = matches!(network, Network::Mainnet | Network::Mutinynet);
    out.unset_if(w.rgs_enable.is_none(), "enable", public_peers, "default");
    out.optional_list("peers", w.rgs_peers.as_deref());
    // Peers are refused while RGS is off, and an explicit `false` keeps it off.
    if w.rgs_peers.is_none() && w.rgs_enable != Some(false) {
        let port = network.node_p2p_port().unwrap_or(9735);
        out.unset(
            "peers",
            format_args!("[\"<node id>@203.0.113.10:{port}\"]"),
            if public_peers {
                "example; default is public peers"
            } else {
                "example; needs enable = true"
            },
        );
    }
}

/// POSIX, then S3: alternatives, so only one of them can be uncommented.
fn unset_backup(out: &mut Toml) {
    out.unset_table(
        "backup",
        "example; backs up PostgreSQL only, never the node's keys_mnemonic",
    );
    out.unset("directory", "\"/mnt/backup\"", "example, on another disk");
    out.unset_table("backup", "or S3 instead, which must be encrypted");
    out.unset("type", "\"s3\"", "example");
    out.unset_table("backup.encryption", "required for S3");
    out.unset("enable", true, "example");
    out.unset(
        "passphrase_file",
        "\"/run/secrets/backup-passphrase\"",
        "example",
    );
    out.unset_table("backup.s3", "example");
    out.unset("bucket", "\"my-bucket\"", "example");
    out.unset("endpoint", "\"s3.example.com\"", "example");
    out.unset("region", "\"us-east-1\"", "example");
    out.unset("key_file", "\"/run/secrets/s3-key\"", "example");
    out.unset(
        "secret_key_file",
        "\"/run/secrets/s3-secret-key\"",
        "example",
    );
    out.unset("uri_style", "\"host\"", "default");
    out.unset("path_prefix", "\"/my-node\"", "example");
}

fn unset_proxy(out: &mut Toml, rgs: bool) {
    out.unset_table("proxy", "example; TLS proxy with ACME certificates");
    out.unset(
        "bind_addresses",
        "[\"0.0.0.0\"]",
        "example; default is loopback",
    );
    out.unset("firewall_interfaces", "[\"eth0\"]", "example; default none");
    out.unset_table("proxy.acme", "certificate account");
    out.unset("email", "\"admin@example.com\"", "example");
    out.unset("accept_terms", true, "example; accepts the CA's terms");
    let vhosts = [VhostKind::Vss, VhostKind::Esplora, VhostKind::Rgs];
    for kind in vhosts.into_iter().filter(|k| rgs || *k != VhostKind::Rgs) {
        out.unset_table(&format!("proxy.{kind}"), "example");
        out.unset("domain", format_args!("\"{kind}.example.com\""), "example");
    }
}

fn encryption(out: &mut Toml, passphrase_file: &str) {
    out.table("backup.encryption");
    out.value("enable", true);
    out.string("passphrase_file", passphrase_file);
}

fn proxy(out: &mut Toml, p: &ProxyConfig) {
    out.table("proxy");
    out.optional_list("bind_addresses", p.bind_addresses.as_deref());
    out.optional_list("firewall_interfaces", p.firewall_interfaces.as_deref());
    out.optional("http_redirect", p.http_redirect);
    out.table("proxy.acme");
    match &p.tls {
        ProxyTls::Acme {
            email,
            accept_terms,
            dns_provider,
            environment_file,
        } => {
            out.optional_string("email", email.as_deref());
            out.value("accept_terms", accept_terms);
            out.optional_string("dns_provider", dns_provider.as_deref());
            out.optional_string("environment_file", environment_file.as_deref());
        }
        // The schema defaults `proxy.acme.enable` to true.
        ProxyTls::Manual => out.value("enable", false),
    }
    for (kind, v) in p.vhosts() {
        out.table(&format!("proxy.{kind}"));
        out.string("domain", &v.domain);
        out.optional_string("ssl_certificate", v.ssl_certificate.as_deref());
        out.optional_string("ssl_certificate_key", v.ssl_certificate_key.as_deref());
        if kind == VhostKind::Vss {
            out.optional(
                "max_request_body_size",
                p.vss.as_ref().and_then(|v| v.max_request_body_size),
            );
        }
    }
}

#[cfg(test)]
mod tests;
