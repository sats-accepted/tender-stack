use std::path::PathBuf;

use super::*;

#[test]
fn a_failure_names_its_kind_code_and_field() {
    assert_eq!(
        usage(
            "missing_flag",
            Some("--profile"),
            "--profile is required".into()
        )
        .to_string(),
        r#"{"ok":false,"error_kind":"usage","errors":[{"code":"missing_flag","field":"--profile","message":"--profile is required"}]}"#
    );
    let validation = Failure::Validation(vec![
        ValidationError::InvalidDbCache { value: 1 },
        ValidationError::ProxyNoVhosts,
    ]);
    assert_eq!(
        validation.to_json().to_string(),
        r#"{"ok":false,"error_kind":"validation","errors":[{"code":"invalid_db_cache","field":"bitcoind.db_cache","message":"bitcoind.db_cache 1 is outside 4 to 16384"},{"code":"proxy_no_vhosts","field":"proxy","message":"[proxy] needs at least one of [proxy.vss], [proxy.esplora], [proxy.rgs]"}]}"#
    );
    let io = Failure::Scaffold(ScaffoldError::Exists {
        paths: vec![PathBuf::from("tender-stack.toml")],
    });
    assert_eq!(
        io.to_json().to_string(),
        r#"{"ok":false,"error_kind":"io","errors":[{"code":"exists","field":null,"message":"refusing to overwrite tender-stack.toml"}]}"#
    );
}
