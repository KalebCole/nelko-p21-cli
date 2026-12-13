use crate::contract::{hex, Failure, Result};
use serde_json::{json, Value};

#[derive(Default)]
pub struct Response {
    pub bytes: Vec<u8>,
    pub truncated: bool,
}

pub const TIMERS: [u8; 4] = [0, 15, 30, 60];

pub fn status_name(raw: u8) -> &'static str {
    match raw {
        0x00 => "READY",
        0x01 => "LID_OPEN",
        0x02 => "FEEDING",
        0x03 => "PAPER_ERROR",
        0x04 => "NO_PAPER",
        0x10 => "PAUSED",
        0x20 => "BUSY",
        0x24 => "OUT_OF_PAPER",
        0x30 => "LOW_BATTERY",
        0x80 => "OVERHEATED",
        0x90 => "NO_POWER",
        _ => "unknown",
    }
}

pub fn status(reply: &Response) -> Result<u8> {
    Ok(exact(reply, 1, "status")?[0])
}

pub fn battery_bytes(reply: &Response) -> Result<&[u8]> {
    payload(reply, b"BATTERY ", "BATTERY", 2, false)
}

pub fn battery(reply: &Response) -> Result<Value> {
    let p = battery_bytes(reply)?;
    let (high, low) = (p[0] >> 4, p[0] & 15);
    if high > 9 || low > 9 {
        return Err(Failure::new(
            "reply_invalid_bcd",
            "BATTERY returned a charge level outside the BCD range.",
        ));
    }
    if p[1] > 1 {
        return Err(Failure::new(
            "reply_malformed",
            "BATTERY returned an invalid charging flag.",
        ));
    }
    Ok(json!({"percent": high * 10 + low, "charging": p[1] == 1, "percent_reliable": p[1] == 0}))
}

pub fn config(reply: &Response) -> Result<Value> {
    let p = payload(reply, b"CONFIG ", "CONFIG", 10, true)?;
    if p[9] > 1 {
        return Err(Failure::new(
            "reply_malformed",
            "CONFIG returned an invalid beep flag.",
        ));
    }
    Ok(json!({
        "dpi": u16::from_be_bytes([p[0], p[1]]),
        "hardware_version": format!("{}.{}.{}", p[2], p[3], p[4]),
        "firmware_version": format!("{}.{}.{}", p[5], p[6], p[7]),
        "auto_off_code": p[8], "auto_off_minutes": TIMERS.get(usize::from(p[8])),
        "beep": p[9] == 1,
    }))
}

pub fn roll(reply: &Response) -> Result<(u8, Value)> {
    let p = exact(reply, 16, "roll")?;
    let crc = p[..14].iter().fold(0xffffu16, |crc, b| {
        (0..8).fold(crc ^ u16::from(*b), |crc, _| {
            (crc >> 1) ^ if crc & 1 == 1 { 0xa001 } else { 0 }
        })
    });
    if crc != u16::from_be_bytes([p[14], p[15]]) {
        return Err(Failure::new(
            "reply_crc_mismatch",
            "Roll reply did not pass the CRC check.",
        )
        .retryable());
    }
    if p[1] != 12 {
        return Err(Failure::new(
            "reply_malformed",
            "Roll reply did not declare a 12-byte tag.",
        ));
    }
    let readable = p[2..14].iter().any(|b| *b != 0);
    let format = p[3] >> 4;
    let color = match p[4] {
        2 => "transparent",
        3 => "white",
        4 => "pink",
        5 => "blue",
        6 => "yellow",
        _ => "unknown",
    };
    let style = match if format >= 2 { p[7] & 15 } else { p[7] } {
        0 => "continuous",
        1 => "gapped",
        2 => "black-mark",
        _ => "unknown",
    };
    Ok((
        p[0],
        json!({
            "paper_code": readable.then(|| hex(&p[2..14]).to_ascii_uppercase()),
            "tag_readable": readable, "tag_format": format, "trade_flag": p[3] & 15,
            "color": color, "batch": u16::from_be_bytes([p[5], p[6]]), "style": style,
            "gap_mm": (format >= 2 && p[8] != 0).then_some(p[8]),
            "roll_outer_size": p[9], "roll_total_length": p[10], "label_length_mm": p[11],
            "usable_label_width": p[12], "label_width_mm": p[13], "crc_ok": true,
        }),
    ))
}

fn exact<'a>(reply: &'a Response, count: usize, command: &str) -> Result<&'a [u8]> {
    if reply.truncated || reply.bytes.len() != count {
        Err(length_failure(reply, command, count, false))
    } else {
        Ok(&reply.bytes)
    }
}

fn payload<'a>(
    reply: &'a Response,
    prefix: &[u8],
    command: &str,
    minimum: usize,
    allows_extra: bool,
) -> Result<&'a [u8]> {
    let bytes = &reply.bytes;
    let expected = prefix.len() + minimum + 2;
    let wrong_length = || length_failure(reply, command, expected, allows_extra);
    if reply.truncated || bytes.len() < prefix.len() {
        return Err(wrong_length());
    }
    if !bytes[..prefix.len()].eq_ignore_ascii_case(prefix) {
        return Err(Failure::new(
            "reply_wrong_prefix",
            format!("Expected a reply starting with {command}."),
        ));
    }
    let terminated = bytes.ends_with(b"\r\n");
    if bytes.len() < expected - 2
        || (terminated && bytes.len() < expected)
        || (!allows_extra && bytes.len() > expected)
    {
        return Err(wrong_length());
    }
    if !terminated {
        return Err(Failure::new(
            "reply_malformed",
            format!("{command} reply did not end with CRLF."),
        )
        .retryable());
    }
    Ok(&bytes[prefix.len()..bytes.len() - 2])
}

fn length_failure(reply: &Response, command: &str, expected: usize, at_least: bool) -> Failure {
    let least = if at_least { "at least " } else { "" };
    Failure::new(
        "reply_wrong_length",
        format!("Expected {least}{expected} bytes in the {command} reply."),
    )
    .retryable()
    .with_details(json!({
        "expected_bytes": expected, "expected_is_minimum": at_least,
        "received_bytes": reply.bytes.len(), "truncated": reply.truncated,
    }))
}
