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

fn kind(text: &str) -> ParseErrorKind {
    JsonValue::parse(text).expect_err(text).kind
}

fn str_value(text: &str) -> JsonValue {
    JsonValue::Str(text.into())
}

#[test]
fn parses_every_kind_of_value() {
    assert_eq!(
        JsonValue::parse(" {\"a\": [null, true, false, -0, 12, 1.5e2], \"b\": {}, \"c\": []} \n"),
        Ok(JsonValue::Object(vec![
            (
                "a".into(),
                JsonValue::Array(vec![
                    JsonValue::Null,
                    JsonValue::Bool(true),
                    JsonValue::Bool(false),
                    JsonValue::Int(0),
                    JsonValue::Int(12),
                    JsonValue::Float(150.0),
                ])
            ),
            ("b".into(), JsonValue::Object(vec![])),
            ("c".into(), JsonValue::Array(vec![])),
        ]))
    );
}

#[test]
fn keeps_integers_past_i64_exact() {
    // An alias SCID at block 16,000,000.
    let scid = 16_000_000_u64 << 40;
    assert!(scid > i64::MAX as u64);
    assert_eq!(
        JsonValue::parse(&scid.to_string()),
        Ok(JsonValue::Int(i128::from(scid)))
    );
    assert_eq!(
        JsonValue::parse(&u64::MAX.to_string())
            .ok()
            .and_then(|v| v.as_u64()),
        Some(u64::MAX)
    );
    assert_eq!(kind(&"9".repeat(40)), ParseErrorKind::NumberOutOfRange);
    assert_eq!(kind("1e999"), ParseErrorKind::NumberOutOfRange);
}

#[test]
fn decodes_escapes_and_surrogate_pairs() {
    assert_eq!(
        JsonValue::parse(r#""\"\\\/\b\f\n\r\t\u0041\u00e9\ud83d\ude00é""#),
        Ok(str_value("\"\\/\u{8}\u{c}\n\r\tAé😀é"))
    );
    for lone in [
        r#""\ud83d""#,
        r#""\ud83dx""#,
        r#""\ud83d\u0041""#,
        r#""\ude00""#,
    ] {
        assert_eq!(kind(lone), ParseErrorKind::LoneSurrogate, "{lone}");
    }
    assert_eq!(kind(r#""\x""#), ParseErrorKind::InvalidEscape);
    assert_eq!(kind(r#""\u12""#), ParseErrorKind::InvalidEscape);
    assert_eq!(kind("\"a\nb\""), ParseErrorKind::ControlCharacter);
}

#[test]
fn reads_what_it_writes() {
    let text = "a\"\\\u{1}\n😀";
    let written = Json::Object(vec![("k", Json::String(text.into())), ("n", Json::Int(7))]);
    let read = JsonValue::parse(&written.to_string()).expect("valid");
    assert_eq!(read.get("k").and_then(JsonValue::as_str), Some(text));
    assert_eq!(read.get("n").and_then(JsonValue::as_u64), Some(7));
}

#[test]
fn refuses_malformed_input() {
    use ParseErrorKind::{InvalidNumber, TrailingData, UnexpectedByte, UnexpectedEnd};
    for (text, expected) in [
        ("", UnexpectedEnd),
        ("{", UnexpectedEnd),
        ("\"abc", UnexpectedEnd),
        ("[1,]", UnexpectedByte(b']')),
        ("{\"a\":1,}", UnexpectedByte(b'}')),
        ("{a:1}", UnexpectedByte(b'a')),
        ("tru", UnexpectedEnd),
        ("01", TrailingData),
        ("1.", InvalidNumber),
        ("-", InvalidNumber),
        ("1e+", InvalidNumber),
        ("{} {}", TrailingData),
        ("NaN", UnexpectedByte(b'N')),
    ] {
        assert_eq!(kind(text), expected, "{text:?}");
    }
}

#[test]
fn caps_nesting() {
    let nested = |n: usize| "[".repeat(n) + &"]".repeat(n);
    assert!(JsonValue::parse(&nested(MAX_DEPTH)).is_ok());
    assert_eq!(kind(&nested(MAX_DEPTH + 1)), ParseErrorKind::TooDeep);
    assert_eq!(kind(&"[{\"a\":".repeat(100_000)), ParseErrorKind::TooDeep);
}
