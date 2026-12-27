use std::path::PathBuf;

use super::*;

#[test]
fn strings_are_escaped() {
    let escaped = |s: &str| Json::String(s.to_owned()).to_string();
    assert_eq!(escaped(r#"a"b\c/d"#), r#""a\"b\\c/d""#);
    assert_eq!(escaped("\n\r\t"), r#""\n\r\t""#);
    assert_eq!(
        escaped("\u{0}\u{8}\u{c}\u{1b}\u{1f}"),
        r#""\u0000\u0008\u000c\u001b\u001f""#
    );
    assert_eq!(escaped(" é\u{7f}₿"), "\" é\u{7f}₿\"");
}

#[test]
fn values_nest() {
    let value = Json::Object(vec![
        ("a", Json::Null),
        ("b", Json::Array(vec![Json::Bool(true), Json::Bool(false)])),
        ("c", Json::Object(Vec::new())),
        ("d", Json::Array(Vec::new())),
    ]);
    assert_eq!(
        value.to_string(),
        r#"{"a":null,"b":[true,false],"c":{},"d":[]}"#
    );
}

#[test]
fn a_failure_names_its_kind_code_and_field() {
    let usage = Failure::Usage(CliError::MissingFlag { flag: "--profile" });
    assert_eq!(
        usage.to_json().to_string(),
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
        paths: vec![PathBuf::from("lsp.toml")],
    });
    assert_eq!(
        io.to_json().to_string(),
        r#"{"ok":false,"error_kind":"io","errors":[{"code":"exists","field":null,"message":"refusing to overwrite lsp.toml"}]}"#
    );
}
