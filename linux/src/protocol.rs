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
