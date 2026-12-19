use crate::contract::{fields, hex, Failure, Fields, Result};
use crate::raster::Job;
use crate::replies::{self, Response};
use crate::transport::Session;
use serde_json::{json, Value};
use std::time::{Duration, Instant};

pub const READINESS: &[u8] = b"\x1b!?\r\n";
pub const STATUS: &[u8] = b"\x1b!?";
pub const ROLL: &[u8] = b"\x1b!o";
pub const BATTERY: &[u8] = b"BATTERY?\r\n";
pub const CONFIG: &[u8] = b"CONFIG?\r\n";
const READINESS_PROBE_TIMEOUT: Duration = Duration::from_millis(750);
const POLL_INTERVAL: Duration = Duration::from_millis(250);

pub struct Timing {
    pub ack: Duration,
    pub ready: Duration,
}

#[derive(Default)]
pub struct Settings {
    pub timer: Option<u8>,
    pub beep: Option<bool>,
}

impl Settings {
    pub fn writes(&self) -> impl Iterator<Item = Vec<u8>> {
        fn command(prefix: &[u8], byte: u8) -> Vec<u8> {
            [prefix, &[byte], b"\r\n"].concat()
        }
        self.timer
            .map(|t| command(b"TIMER ", t))
            .into_iter()
            .chain(self.beep.map(|b| command(b"BEEP ", u8::from(b))))
    }
}

pub struct Status {
    pub fields: Fields,
    pub warnings: Vec<String>,
    pub summary: String,
}

pub fn status(session: &mut impl Session, timeout: Duration) -> Result<Status> {
    let reply = query(session, STATUS, timeout, true)?;
    let raw = replies::status(&reply)?;
    let (roll_status, roll) = replies::roll(&query(session, ROLL, timeout, true)?)?;
    let battery = query(session, BATTERY, timeout, false)?;
    let name = replies::status_name(raw);
    let mut warnings = Vec::new();
    if raw != 0 {
        warnings.push(format!("Printer status is {name}."));
    }
    if raw != roll_status {
        warnings.push("Printer status changed between the status and roll queries.".into());
    }
    let raw_battery = hex(&battery.bytes);
    let legacy = replies::battery_bytes(&battery).ok();
    let battery_summary = match legacy {
        Some(p) => format!(
            "Battery reply: {raw_battery} ({}, {}; units undecoded).",
            p[0], p[1]
        ),
        None if battery.bytes.is_empty() => {
            warnings.push("The battery query returned no bytes.".into());
            "No battery reply.".into()
        }
        None => {
            warnings.push("The battery reply did not match the observed framing.".into());
            let suffix = if battery.truncated {
                " (truncated)"
            } else {
                ""
            };
            format!("Unparsed battery reply: {raw_battery}{suffix}.")
        }
    };
    let roll_summary = if roll["paper_code"].is_null() {
        "No readable roll tag.".into()
    } else {
        format!(
            "Roll: {}, {}, {} x {} mm.",
            roll["color"].as_str().unwrap_or("unknown"),
            roll["style"].as_str().unwrap_or("unknown"),
            roll["label_width_mm"],
            roll["label_length_mm"]
        )
    };
    let ready_hex = hex(&reply.bytes);
    Ok(Status {
        fields: fields(json!({
            "ready": raw == 0, "readiness_hex": ready_hex, "readiness_truncated": reply.truncated,
            "status": {"name": name, "raw": raw}, "roll": roll,
            "battery": {
                "reply_hex": raw_battery, "reply_bytes": battery.bytes.len(), "reply_truncated": battery.truncated,
                "value": legacy.map(|p| p[0]), "second_byte": legacy.map(|p| p[1]), "units": "undecoded",
            },
        })),
        warnings,
        summary: format!("{name} (0x{ready_hex}).\n{roll_summary}\n{battery_summary}"),
    })
}

pub fn battery(session: &mut impl Session, timeout: Duration) -> Result<Value> {
    replies::battery(&query(session, BATTERY, timeout, true)?)
}

pub fn config(session: &mut impl Session, settings: &Settings, timeout: Duration) -> Result<Value> {
    let mut update = || {
        for command in settings.writes() {
            write(session, &command, false)?;
        }
        let config = replies::config(&query(session, CONFIG, timeout, true)?)?;
        let reason = if settings.timer.is_some_and(|t| config["auto_off_code"] != t) {
            Some("CONFIG read-back did not confirm the auto-off timer.")
        } else if settings.beep.is_some_and(|b| config["beep"] != b) {
            Some("CONFIG read-back did not confirm the beep setting.")
        } else {
            None
        };
        match reason {
            Some(message) => Err(Failure::new("config_verification_failed", message)
                .with_details(json!({"config": config}))),
            None => Ok(config),
        }
    };
    update().map_err(|mut failure| {
        if settings.timer.is_some() || settings.beep.is_some() {
            failure.retryable = false;
            failure
                .details
                .insert("settings_may_have_changed".into(), json!(true));
        }
        failure
    })
}

pub fn submit(
    session: &mut impl Session,
    job: &Job,
    timing: &Timing,
    poll: bool,
) -> Result<Fields> {
    wait_ready(session, timing.ready, poll)?;
    write(session, &job.bytes, true)?;
    let ack = session.response(Instant::now() + timing.ack);
    if ack.bytes.is_empty() {
        return Err(Failure::new(
            "ack_timeout",
            "No acknowledgement bytes arrived after the job write.",
        )
        .uncertain());
    }
    if ack.bytes.len() != 16 || ack.truncated {
        return Err(
            Failure::new("ack_invalid", "Expected a 16-byte acknowledgement.")
                .uncertain()
                .with_details(
                    json!({"received_bytes": ack.bytes.len(), "truncated": ack.truncated}),
                ),
        );
    }
    let mut result = job.fields();
    result.extend(fields(json!({
        "state": "acknowledged", "printer_acknowledged": true,
        "ack_hex": hex(&ack.bytes), "ack_bytes": ack.bytes.len(),
    })));
    Ok(result)
}

fn wait_ready(session: &mut impl Session, timeout: Duration, poll: bool) -> Result<()> {
    let deadline = Instant::now() + timeout;
    loop {
        let probe_deadline = deadline.min(Instant::now() + READINESS_PROBE_TIMEOUT);
        write(session, READINESS, false)?;
        let reply = session.response(probe_deadline);
        if !reply.truncated && reply.bytes == [0] {
            return Ok(());
        }
        if reply.truncated || reply.bytes.len() > 1 || (!poll && !reply.bytes.is_empty()) {
            return Err(Failure::new(
                "not_ready",
                "Readiness did not return exactly one zero byte.",
            )
            .retryable());
        }
        if !poll || Instant::now() + POLL_INTERVAL >= deadline {
            return Err(Failure::new(
                "readiness_timeout",
                "No ready response arrived before the readiness gate ended.",
            )
            .retryable());
        }
        std::thread::sleep(POLL_INTERVAL);
    }
}

fn query(
    session: &mut impl Session,
    bytes: &[u8],
    timeout: Duration,
    requires_reply: bool,
) -> Result<Response> {
    write(session, bytes, false)?;
    let reply = session.response(Instant::now() + timeout);
    if requires_reply && reply.bytes.is_empty() {
        return Err(Failure::new(
            "reply_timeout",
            "No reply bytes arrived before the query timeout.",
        )
        .retryable());
    }
    Ok(reply)
}

fn write(session: &mut impl Session, mut bytes: &[u8], is_job: bool) -> Result<()> {
    let mut attempted = false;
    while !bytes.is_empty() {
        let n = session.mtu().min(bytes.len());
        if n == 0 {
            let failure = Failure::new(
                "transport_write_failed",
                "The Bluetooth session has no usable MTU.",
            )
            .retryable();
            return Err(if is_job && attempted {
                failure.uncertain()
            } else {
                failure
            });
        }
        if session.write(&bytes[..n]).is_err() {
            let failure = Failure::new(
                "transport_write_failed",
                "A Bluetooth session write failed.",
            );
            return Err(if is_job {
                failure.uncertain()
            } else {
                failure.retryable()
            });
        }
        attempted = true;
        bytes = &bytes[n..];
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::replies::Response;
    use std::{collections::VecDeque, io};

    struct Fake {
        mtu: usize,
        writes: Vec<Vec<u8>>,
        replies: VecDeque<Response>,
    }

    impl Fake {
        fn new(replies: &[&[u8]]) -> Self {
            Self {
                mtu: 64,
                writes: Vec::new(),
                replies: replies.iter().map(|bytes| Response {
                    bytes: bytes.to_vec(), truncated: false,
                }).collect(),
            }
        }
    }

    impl Session for Fake {
        fn mtu(&self) -> usize { self.mtu }
        fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
            self.writes.push(bytes.to_vec());
            Ok(())
        }
        fn response(&mut self, _: Instant) -> Response {
            self.replies.pop_front().unwrap_or_default()
        }
    }

    fn job() -> Job {
        Job::new(crate::raster::Bitmap::from_text(&["x".into()]).unwrap())
    }

    fn config_reply(timer: u8, beep: u8) -> &'static [u8] {
        Box::leak([b"CONFIG ".as_slice(), &[2, 88, 1, 2, 3, 4, 5, 6, timer, beep], b"\r\n"].concat().into_boxed_slice())
    }

    #[test]
    fn settings_writes_cover_empty_each_setting_and_both() {
        assert_eq!(Settings::default().writes().count(), 0);
        assert_eq!(Settings { timer: Some(15), beep: None }.writes().collect::<Vec<_>>(), [b"TIMER \x0f\r\n".to_vec()]);
        for (setting, byte) in [(false, 0), (true, 1)] {
            assert_eq!(Settings { timer: None, beep: Some(setting) }.writes().collect::<Vec<_>>(), [vec![b'B', b'E', b'E', b'P', b' ', byte, b'\r', b'\n']]);
        }
        assert_eq!(Settings { timer: Some(30), beep: Some(true) }.writes().collect::<Vec<_>>(), [b"TIMER \x1e\r\n".to_vec(), b"BEEP \x01\r\n".to_vec()]);
    }

    #[test]
    fn config_without_settings_reads_and_parses_config() {
        let result = config(&mut Fake::new(&[config_reply(1, 1)]), &Settings::default(), Duration::ZERO).unwrap();
        assert_eq!(result["dpi"], 600);
        assert_eq!(result["auto_off_code"], 1);
        assert_eq!(result["beep"], true);
    }

    #[test]
    fn config_matching_settings_succeed() {
        let mut session = Fake::new(&[config_reply(2, 0)]);
        let result = config(&mut session, &Settings { timer: Some(2), beep: Some(false) }, Duration::ZERO).unwrap();
        assert_eq!(result["auto_off_code"], 2);
        assert_eq!(session.writes, [b"TIMER \x02\r\n".to_vec(), b"BEEP \x00\r\n".to_vec(), CONFIG.to_vec()]);
    }

    #[test]
    fn config_mismatch_is_nonretryable_and_may_have_changed() {
        let err = config(&mut Fake::new(&[config_reply(1, 1)]), &Settings { timer: Some(2), beep: None }, Duration::ZERO).unwrap_err();
        assert_eq!(err.code, "config_verification_failed");
        assert!(!err.retryable);
        assert_eq!(err.details["settings_may_have_changed"], true);
    }

    #[test]
    fn battery_parses_and_empty_reply_times_out() {
        assert_eq!(battery(&mut Fake::new(&[b"BATTERY \x42\x00\r\n"]), Duration::ZERO).unwrap()["percent"], 42);
        assert_eq!(battery(&mut Fake::new(&[b""]), Duration::ZERO).unwrap_err().code, "reply_timeout");
    }

    #[test]
    fn readiness_rejects_nonzero_and_empty_poll_times_out() {
        assert_eq!(wait_ready(&mut Fake::new(&[b"\x01"]), Duration::ZERO, false).unwrap_err().code, "not_ready");
        assert_eq!(wait_ready(&mut Fake::new(&[]), Duration::ZERO, true).unwrap_err().code, "readiness_timeout");
    }

    #[test]
    fn readiness_accepts_ready_on_first_probe() {
        let mut session = Fake::new(&[b"\0"]);
        assert!(wait_ready(&mut session, Duration::from_millis(10), false).is_ok());
        assert_eq!(session.writes, [READINESS.to_vec()]);
    }

    #[test]
    fn submit_acknowledgement_success_timeout_and_invalid_length() {
        let timing = Timing { ack: Duration::ZERO, ready: Duration::from_millis(10) };
        let mut ok = Fake::new(&[b"\0", b"0123456789abcdef"]);
        assert_eq!(submit(&mut ok, &job(), &timing, false).unwrap()["state"], "acknowledged");
        let mut empty = Fake::new(&[b"\0", b""]);
        let err = submit(&mut empty, &job(), &timing, false).unwrap_err();
        assert_eq!(err.code, "ack_timeout");
        let mut short = Fake::new(&[b"\0", b"short"]);
        assert_eq!(submit(&mut short, &job(), &timing, false).unwrap_err().code, "ack_invalid");
    }

    #[test]
    fn writes_are_chunked_to_mtu_and_zero_mtu_fails() {
        let mut session = Fake::new(&[]);
        session.mtu = 3;
        write(&mut session, b"abcdefgh", false).unwrap();
        assert_eq!(session.writes, [b"abc".to_vec(), b"def".to_vec(), b"gh".to_vec()]);
        session.mtu = 0;
        assert_eq!(write(&mut session, b"x", false).unwrap_err().code, "transport_write_failed");
    }
}
