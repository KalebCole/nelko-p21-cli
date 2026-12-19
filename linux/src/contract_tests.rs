use crate::contract::{
    hex, redact, sanitize_json, sha256, terminal_control, terminal_safe, Failure,
};
use serde_json::json;

fn separated(bytes: [u8; 6], sep: char) -> String {
    bytes
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<Vec<_>>()
        .join(&sep.to_string())
}

fn compact(bytes: [u8; 6]) -> String {
    bytes
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>()
}

fn mixed_case(input: &str) -> String {
    input
        .chars()
        .enumerate()
        .map(|(index, ch)| {
            if ch.is_ascii_hexdigit() && index % 2 == 0 {
                ch.to_ascii_uppercase()
            } else {
                ch
            }
        })
        .collect()
}

#[test]
fn redact_replaces_separated_and_compact_tokens() {
    let colon = mixed_case(&separated([0x0a, 0x1b, 0x2c, 0x3d, 0x4e, 0x5f], ':'));
    let hyphen = mixed_case(&separated([0x60, 0x71, 0x82, 0x93, 0xa4, 0xb5], '-'));
    let no_sep = mixed_case(&compact([0xc6, 0xd7, 0xe8, 0xf9, 0x0a, 0x1b]));

    let at_start = format!("{} tail", colon);
    let in_middle = format!("head {} tail", hyphen);
    let at_end = format!("head {}", no_sep);
    let two_tokens = format!("{} and {}", colon, no_sep);

    assert_eq!(redact(&at_start), "[redacted] tail");
    assert_eq!(redact(&in_middle), "head [redacted] tail");
    assert_eq!(redact(&at_end), "head [redacted]");
    assert_eq!(redact(&two_tokens), "[redacted] and [redacted]");
}

#[test]
fn redact_leaves_non_matches_unchanged() {
    let compact_token = compact([0x1a, 0x2b, 0x3c, 0x4d, 0x5e, 0x6f]);
    let eleven = compact_token[..11].to_string();
    let thirteen = format!("{}7", compact_token);
    let wrong_separator = separated([0x10, 0x20, 0x30, 0x40, 0x50, 0x60], '.');
    let too_few_groups = [0x10_u8, 0x20, 0x30, 0x40, 0x50]
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<Vec<_>>()
        .join(":");

    let examples = [
        format!("value {eleven}"),
        format!("value {thirteen}"),
        format!("value {wrong_separator}"),
        format!("value {too_few_groups}"),
        "just text".to_string(),
        String::new(),
    ];

    for value in examples {
        assert_eq!(redact(&value), value);
    }
}

#[test]
fn redact_preserves_utf8_boundaries() {
    let token = separated([0xde, 0xad, 0xbe, 0xef, 0x12, 0x34], ':');
    let message = format!("前{}後🙂", token);
    assert_eq!(redact(&message), "前[redacted]後🙂");
}

#[test]
fn terminal_control_matches_expected_ranges() {
    for ch in ['\u{0000}', '\u{001f}', '\u{007f}', '\u{00ad}', '\u{200e}', '\u{202e}', '\u{2060}', '\u{feff}', '\u{fff9}', '\u{e0001}', '\u{e007f}'] {
        assert!(terminal_control(ch), "expected control for U+{:04X}", ch as u32);
    }

    for ch in ['A', 'é', '🙂'] {
        assert!(!terminal_control(ch), "expected printable for U+{:04X}", ch as u32);
    }
}

#[test]
fn terminal_safe_applies_redaction_and_replaces_controls_with_spaces() {
    let token = separated([0x11, 0x22, 0x33, 0x44, 0x55, 0x66], ':');
    let input = format!("line1\n{}\t\u{200e}line2\u{007f}", token);

    assert_eq!(terminal_safe(&input), "line1 [redacted]  line2 ");
}

#[test]
fn sanitize_json_redacts_nested_strings_only() {
    let token_a = compact([0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff]);
    let token_b = separated([0x01, 0x23, 0x45, 0x67, 0x89, 0xab], '-');
    let mut value = json!({
        "top": format!("keep {}", token_a),
        "nested": {
            "array": [
                format!("{} end", token_b),
                42,
                true,
                null,
                { "deep": token_a.clone() }
            ]
        },
        "number": 7,
        "bool": false
    });

    sanitize_json(&mut value);

    assert_eq!(value["top"], "keep [redacted]");
    assert_eq!(value["nested"]["array"][0], "[redacted] end");
    assert_eq!(value["nested"]["array"][1], 42);
    assert_eq!(value["nested"]["array"][2], true);
    assert_eq!(value["nested"]["array"][3], json!(null));
    assert_eq!(value["nested"]["array"][4]["deep"], "[redacted]");
    assert_eq!(value["number"], 7);
    assert_eq!(value["bool"], false);
}

#[test]
fn hex_and_sha256_match_known_vectors() {
    assert_eq!(hex(&[0x00, 0x01, 0xab, 0xff]), "0001abff");
    assert_eq!(
        sha256(b""),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        sha256(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
}

#[test]
fn failure_invalid_defaults_and_json_shape() {
    let failure = Failure::invalid("bad input");

    assert_eq!(failure.exit(), 2);
    assert!(!failure.retryable);
    assert!(!failure.may_have_printed);
    assert_eq!(
        failure.hint(),
        "Run the command with --help and check the input."
    );

    let payload = failure.json();
    assert_eq!(payload["code"], "invalid_request");
    assert_eq!(payload["message"], "bad input");
    assert_eq!(payload["retryable"], false);
    assert_eq!(payload["job_may_have_printed"], false);
    assert!(payload.get("details").is_none());
}

#[test]
fn failure_retryable_and_details_are_reported() {
    let failure = Failure::new("transport_busy", "busy")
        .retryable()
        .with_details(json!({"attempt": 2, "note": "retry"}));

    assert_eq!(failure.exit(), 6);
    assert!(failure.retryable);

    let payload = failure.json();
    assert_eq!(payload["retryable"], true);
    assert_eq!(payload["job_may_have_printed"], false);
    assert_eq!(payload["details"]["attempt"], 2);
    assert_eq!(payload["details"]["note"], "retry");
}

#[test]
fn failure_uncertain_transport_write_uses_ambiguous_exit() {
    let failure = Failure::new("transport_write_failed", "write failed")
        .retryable()
        .uncertain();

    assert_eq!(failure.exit(), 8);
    assert!(failure.may_have_printed);

    let payload = failure.json();
    assert_eq!(payload["retryable"], false);
    assert_eq!(payload["job_may_have_printed"], true);
}

#[test]
fn failure_uncertain_other_code_keeps_normal_exit() {
    let failure = Failure::new("reply_timeout", "timed out").uncertain();
    assert_eq!(failure.exit(), 6);
}

#[test]
fn failure_hint_prefers_linux_hint_when_present() {
    let failure = Failure::new("device_not_found", "missing");
    assert_eq!(
        failure.hint(),
        "Pair the P21 with bluetoothctl, then run: sudo rfcomm bind 0 <P21_ADDRESS> 1"
    );
}
