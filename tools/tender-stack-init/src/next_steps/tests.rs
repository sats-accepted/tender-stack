use std::path::PathBuf;

use super::*;
use crate::model::*;
use crate::scaffold::Overwrite;

fn wallet(backup: Option<BackupConfig>, proxy: Option<ProxyConfig>) -> Deployment {
    Deployment {
        network: Network::Mutinynet,
        host: HostConfig::default(),
        bitcoind: BitcoindConfig::default(),
        metrics: None,
        profile: ProfileConfig::WalletBackend(WalletStack {
            wallet: WalletBackendConfig::default(),
            backup,
            proxy,
        }),
    }
}

fn file() -> Target {
    Target::File {
        path: PathBuf::from("tender-stack.toml"),
        overwrite: Overwrite::Refuse,
    }
}

#[test]
fn stdout_is_followed_by_nothing() {
    let d = wallet(None, None);
    assert_eq!(next_steps(&Target::Stdout, &d, &Report::default()), "");
}

#[test]
fn every_named_file_is_listed_with_its_key() {
    let s3 = BackupConfig::S3(S3Backup {
        passphrase_file: "/s/pass".into(),
        bucket: "bucket".into(),
        endpoint: "s3.example.com".into(),
        region: "r".into(),
        key_file: "/s/key".into(),
        secret_key_file: "/s/secret".into(),
        uri_style: S3UriStyle::Host,
        path_prefix: "/node".into(),
    });
    let proxy = ProxyConfig {
        bind_addresses: None,
        firewall_interfaces: None,
        http_redirect: None,
        tls: ProxyTls::Acme {
            email: Some("a@example.com".into()),
            accept_terms: true,
            dns_provider: Some("cloudflare".into()),
            environment_file: Some("/s/dns".into()),
        },
        vss: None,
        esplora: Some(VhostConfig {
            domain: "esplora.example.com".into(),
            ssl_certificate: Some("/s/cert".into()),
            ssl_certificate_key: Some("/s/cert-key".into()),
        }),
        rgs: None,
    };
    assert_eq!(
        next_steps(&file(), &wallet(Some(s3), Some(proxy)), &Report::default()),
        concat!(
            "tender-stack init: wrote tender-stack.toml\n",
            "Create these files on the target host before deploying to it:\n",
            "  /s/key  (backup.s3.key_file)\n",
            "  /s/secret  (backup.s3.secret_key_file)\n",
            "  /s/pass  (backup.encryption.passphrase_file)\n",
            "  /s/dns  (proxy.acme.environment_file)\n",
            "  /s/cert  (proxy.esplora.ssl_certificate)\n",
            "  /s/cert-key  (proxy.esplora.ssl_certificate_key)\n",
        )
    );
}

#[test]
fn a_directory_is_quoted_for_the_shell() {
    let target = Target::Repository {
        dir: PathBuf::from("my node"),
        overwrite: Overwrite::Refuse,
        git: Git::Stage,
    };
    let out = next_steps(&target, &wallet(None, None), &Report::default());
    assert!(out.contains("\n  cd 'my node'\n"), "{out}");
}

#[test]
fn a_node_profile_names_the_metrics_token() {
    let mut d = wallet(None, None);
    d.profile = ProfileConfig::PrivateNode(PrivateNodeConfig::default());
    d.metrics = Some(MetricsConfig {
        remote_write_bearer_token_file: Some("/run/secrets/token".into()),
        ..MetricsConfig::default()
    });
    assert_eq!(
        d.secret_paths(),
        [(
            "metrics.remote_write_bearer_token_file".to_owned(),
            "/run/secrets/token"
        )]
    );
}
