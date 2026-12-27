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
