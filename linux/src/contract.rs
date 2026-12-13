use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::fmt::Write as _;
use std::sync::LazyLock;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
pub type Fields = Map<String, Value>;
pub type Result<T> = std::result::Result<T, Failure>;

// Both the Linux parser and schema output use the public contract from Swift.
pub static SCHEMA: LazyLock<Value> = LazyLock::new(|| {
    let mut schema: Value =
        serde_json::from_str(include_str!("../../contract/fixtures/schema.json"))
            .expect("checked-in schema is valid JSON");
    schema["version"] = json!(VERSION);
    schema
});

#[derive(Debug)]
pub struct Failure {
    pub code: &'static str,
    pub message: String,
    pub retryable: bool,
    pub may_have_printed: bool,
    pub details: Fields,
    // Preserve the exit class when a batch adds uncertainty from earlier jobs.
    ambiguous_write: bool,
}

impl Failure {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retryable: false,
            may_have_printed: false,
            details: Fields::new(),
            ambiguous_write: false,
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new("invalid_request", message)
    }

    pub fn retryable(mut self) -> Self {
        self.retryable = true;
        self
    }

    pub fn uncertain(mut self) -> Self {
        self.may_have_printed = true;
        self.ambiguous_write = self.code == "transport_write_failed";
        self
    }

    pub fn with_details(mut self, details: Value) -> Self {
        self.details = fields(details);
        self
    }

    fn metadata(&self) -> &Value {
        SCHEMA["errors"]
            .as_array()
            .and_then(|errors| errors.iter().find(|e| e["code"] == self.code))
            .expect("error code is in the contract")
    }

    pub fn hint(&self) -> &str {
        let metadata = self.metadata();
        metadata["linux_hint"]
            .as_str()
            .or_else(|| metadata["hint"].as_str())
            .expect("error hint")
    }

    pub fn exit(&self) -> u8 {
        let key = if self.ambiguous_write {
            "ambiguous_exit_code"
        } else {
            "exit_code"
        };
        self.metadata()[key].as_u64().expect("exit code") as u8
    }

    pub fn json(&self) -> Value {
        let mut value = json!({
            "code": self.code, "message": self.message, "hint": self.hint(),
            "retryable": self.retryable && !self.may_have_printed,
            "job_may_have_printed": self.may_have_printed,
        });
        if !self.details.is_empty() {
            value["details"] = json!(self.details);
        }
        value
    }
}

pub fn fields(value: Value) -> Fields {
    match value {
        Value::Object(object) => object,
        _ => unreachable!("expected object"),
    }
}

pub fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(out, "{byte:02x}");
    }
    out
}

pub fn sha256(bytes: &[u8]) -> String {
    hex(&Sha256::digest(bytes))
}

pub fn redact(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = String::new();
    let (mut index, mut copy_from) = (0, 0);
    while index < bytes.len() {
        let separated = bytes.get(index..index + 17).is_some_and(|candidate| {
            candidate.iter().enumerate().all(|(i, b)| {
                if i % 3 == 2 {
                    matches!(b, b':' | b'-')
                } else {
                    b.is_ascii_hexdigit()
                }
            })
        });
        let compact = (index == 0 || !bytes[index - 1].is_ascii_hexdigit())
            && bytes
                .get(index..index + 12)
                .is_some_and(|b| b.iter().all(u8::is_ascii_hexdigit))
            && !bytes.get(index + 12).is_some_and(u8::is_ascii_hexdigit);
        let len = if separated {
            17
        } else if compact {
            12
        } else {
            0
        };
        if len == 0 {
            index += 1;
        } else {
            // A match starts and ends on ASCII characters, so both boundaries are valid UTF-8.
            out.push_str(&value[copy_from..index]);
            out.push_str("[redacted]");
            index += len;
            copy_from = index;
        }
    }
    out.push_str(&value[copy_from..]);
    out
}

pub fn terminal_control(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{00ad}' | '\u{061c}' | '\u{180e}' |
        '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' |
        '\u{2060}'..='\u{206f}' | '\u{feff}' | '\u{fff9}'..='\u{fffb}' |
        '\u{e0001}' | '\u{e0020}'..='\u{e007f}')
}

pub fn terminal_safe(value: &str) -> String {
    redact(value)
        .chars()
        .map(|c| if terminal_control(c) { ' ' } else { c })
        .collect()
}

pub fn sanitize_json(value: &mut Value) {
    match value {
        Value::String(s) => *s = redact(s),
        Value::Object(map) => map.values_mut().for_each(sanitize_json),
        Value::Array(values) => values.iter_mut().for_each(sanitize_json),
        _ => {}
    }
}

#[cfg(test)]
pub fn unhex(input: &str) -> Vec<u8> {
    input
        .as_bytes()
        .chunks_exact(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect()
}
