//! Spec 11: a `Deployment` as TOML 1.0, the same bytes for the same value.

use std::fmt::Write as _;

use crate::model::*;

pub fn render(d: &Deployment) -> String {
    let mut out = Toml(String::from(
        "# Written by lsp-init (spec 11). Secrets are named by file path, never written here.\n\
         schema_version = 1\n",
    ));
    out.string("profile", d.profile.kind().as_str());
    out.string("network", d.network.as_str());

    out.table("host");
    out.value("hardened", d.host.hardened);
    out.optional_string("hostname", d.host.hostname.as_deref());

    bitcoind(&mut out, &d.bitcoind);
    match &d.profile {
        ProfileConfig::PrivateNode(n) => node(&mut out, None, None, &n.listener),
        ProfileConfig::RoutingNode(n) => node(
            &mut out,
            Some(&n.alias),
            n.announcement_addresses.as_deref(),
            &n.listener,
        ),
        ProfileConfig::WalletBackend(stack) => wallet_stack(&mut out, stack),
        ProfileConfig::FullLsp(full) => {
            node(
                &mut out,
                full.alias.as_deref(),
                full.announcement_addresses.as_deref(),
                &full.listener,
            );
            lsps2(&mut out, &full.lsps2);
            wallet_stack(&mut out, &full.stack);
        }
    }
    out.0
}

struct Toml(String);

impl Toml {
    fn table(&mut self, name: &str) {
        let _ = write!(self.0, "\n[{name}]\n");
    }

    fn comment(&mut self, text: &str) {
        let _ = writeln!(self.0, "# {text}");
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

fn bitcoind(out: &mut Toml, b: &BitcoindConfig) {
    if b.txindex.is_some() || b.db_cache.is_some() {
        out.table("bitcoind");
        out.optional("txindex", b.txindex);
        out.optional("db_cache", b.db_cache);
    }
    if let Some(p2p) = &b.p2p {
        out.table("bitcoind.p2p");
        if p2p.listen == Some(true) && p2p.bind.is_none() {
            out.comment("listen = true without bind: Bitcoin Core listens on every interface.");
        }
        out.optional("listen", p2p.listen);
        out.optional("port", p2p.port);
        out.optional_list("bind", p2p.bind.as_deref());
        out.optional_list("firewall_interfaces", p2p.firewall_interfaces.as_deref());
    }
}

fn node(out: &mut Toml, alias: Option<&str>, announce: Option<&[String]>, l: &NodeListener) {
    if alias.is_none() && announce.is_none() && *l == NodeListener::default() {
        return;
    }
    out.table("node");
    out.optional_string("alias", alias);
    out.optional_list("announcement_addresses", announce);
    out.optional_string("bind_address", l.bind_address.as_deref());
    out.optional_list("firewall_interfaces", l.firewall_interfaces.as_deref());
    out.optional_string("log_level", l.log_level.map(LogLevel::as_str));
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
}

fn wallet_stack(out: &mut Toml, stack: &WalletStack) {
    let w = &stack.wallet;
    if w.fulcrum_enable {
        out.table("wallet_backend.fulcrum");
        out.value("enable", true);
    }
    if w.rgs_enable.is_some() || w.rgs_peers.is_some() {
        out.table("wallet_backend.rgs");
        out.optional("enable", w.rgs_enable);
        out.optional_list("peers", w.rgs_peers.as_deref());
    }
    match &stack.backup {
        None => {}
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
    }
    if let Some(p) = &stack.proxy {
        proxy(out, p);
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
