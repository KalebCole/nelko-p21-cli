use crate::contract::{
    fields, hex, redact, sanitize_json, terminal_control, terminal_safe, Failure, Fields, Result,
    SCHEMA, VERSION,
};
use crate::files::{self, Label};
use crate::protocol::{self, Settings, Timing};
use crate::raster::{Job, HEIGHT, WIDTH};
use crate::replies::TIMERS;
use crate::transport::{self, Session};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Clone, Copy)]
enum Mode {
    Human,
    Json,
    Plain,
}

pub struct Reply {
    pub stdout: String,
    pub stderr: String,
    pub exit: u8,
}

struct Outcome {
    fields: Fields,
    human: String,
    warnings: Vec<String>,
}

impl Outcome {
    fn new(fields: impl Into<Value>, human: impl Into<String>) -> Self {
        Self {
            fields: crate::contract::fields(fields.into()),
            human: human.into(),
            warnings: Vec::new(),
        }
    }

    fn plan(action: &str, human: &str) -> Self {
        Self::new(json!({"action":action,"state":"planned"}), human)
    }
}

#[derive(Default)]
struct Invocation<'a> {
    command: Option<&'static Value>,
    flags: BTreeMap<&'static str, Vec<&'a str>>,
    help: bool,
}

impl<'a> Invocation<'a> {
    fn parse(args: &'a [String]) -> (Self, Option<Failure>) {
        let mut invocation = Self::default();
        let mut invalid = None;
        let mut args = args.iter().map(String::as_str);
        let all_flags = globals()
            .iter()
            .chain(commands().iter().flat_map(command_flags));
        while let Some(arg) = args.next() {
            if let Some(flag) = all_flags
                .clone()
                .find(|f| array(&f["names"]).iter().any(|n| n == arg))
            {
                let name = flag_name(flag);
                let present = invocation.flags.contains_key(name);
                if flag["value"].is_null() {
                    invocation.flags.entry(name).or_default();
                } else if let Some(value) = args.next() {
                    if present && flag["repeatable"] != true {
                        invalid.get_or_insert_with(|| {
                            Failure::invalid(format!("Pass {name} only once."))
                        });
                    }
                    invocation.flags.entry(name).or_default().push(value);
                } else {
                    invalid.get_or_insert_with(|| {
                        Failure::invalid(format!("Missing a value for {name}."))
                    });
                }
            } else if arg == "help" && invocation.command.is_none() && !invocation.help {
                invocation.help = true;
            } else if let Some(command) = commands()
                .iter()
                .find(|c| c["name"] == arg || aliases(c).iter().any(|alias| alias == arg))
                .filter(|_| invocation.command.is_none())
            {
                invocation.command = Some(command);
            } else {
                invalid.get_or_insert_with(|| {
                    Failure::invalid("Unrecognized command, flag, or positional argument.")
                });
            }
        }
        (invocation, invalid)
    }

    fn has(&self, flag: &str) -> bool {
        self.flags.contains_key(flag)
    }
    fn value(&self, flag: &str) -> Option<&'a str> {
        self.flags.get(flag)?.first().copied()
    }

    fn validate(&self, color: &str) -> Result<()> {
        if self.has("--plain") && self.has("--json") {
            return Err(Failure::invalid("Choose either JSON or plain output."));
        }
        if !matches!(color, "auto" | "always" | "never") {
            return Err(Failure::invalid("--color accepts auto, always, or never."));
        }
        let allowed = globals()
            .iter()
            .chain(self.command.into_iter().flat_map(command_flags));
        if !self
            .flags
            .keys()
            .all(|key| allowed.clone().any(|f| flag_name(f) == *key))
        {
            return Err(Failure::invalid("A flag does not apply to this command."));
        }
        Ok(())
    }

    fn path(&self, option: &str) -> Result<PathBuf> {
        let raw = self
            .value(option)
            .filter(|p| files::valid_path(p))
            .ok_or_else(|| {
                Failure::invalid(format!("Supply a nonempty file path with {option}."))
            })?;
        files::absolute(Path::new(raw))
    }

    fn label(&self) -> Result<Label> {
        match (self.has("--png"), self.flags.get("--text")) {
            (true, None) => Ok(Label::Png(self.path("--png")?)),
            (false, Some(lines)) => Ok(Label::Text(
                lines.iter().map(|line| (*line).to_owned()).collect(),
            )),
            _ => Err(Failure::invalid(
                "Supply exactly one label input: --png or one or more --text flags.",
            )),
        }
    }

    fn settings(&self) -> Result<Settings> {
        let mut settings = Settings::default();
        if let Some(minutes) = self.value("--timeout") {
            settings.timer = Some(
                TIMERS
                    .iter()
                    .position(|t| t.to_string() == minutes)
                    .ok_or_else(|| {
                        Failure::invalid("--timeout must be 0, 15, 30, or 60 minutes.")
                    })? as u8,
            );
        }
        settings.beep = match self.value("--beep") {
            Some("on") => Some(true),
            Some("off") => Some(false),
            Some(_) => return Err(Failure::invalid("--beep must be on or off.")),
            None => None,
        };
        Ok(settings)
    }

    fn seconds(&self, flag: &str, default: f64) -> Result<Duration> {
        let number = match self.value(flag) {
            None => default,
            Some(raw) => raw
                .parse()
                .ok()
                .filter(|n| (0.05..=60.0).contains(n))
                .ok_or_else(|| {
                    Failure::invalid(format!("{flag} must be between 0.05 and 60 seconds."))
                })?,
        };
        Ok(Duration::from_secs_f64(number))
    }

    fn connection<'b>(
        &'b self,
        env_device: Option<&'b str>,
        tty_root: &'b Path,
    ) -> Result<Connection<'b>> {
        let selector = self.value("--device");
        let path = selector
            .or(env_device.filter(|s| !s.is_empty()))
            .map(Path::new);
        if path.is_some_and(|p| !p.is_absolute()) {
            return Err(Failure::invalid(
                "On Linux, --device and NELKO_P21_DEVICE require an absolute tty path.",
            ));
        }
        Ok(Connection {
            path,
            tty_root,
            confirmed: self.has("--yes"),
            open_timeout: self.seconds("--acl-timeout", 5.0)?,
            timing: Timing {
                ack: self.seconds("--ack-timeout", 10.0)?,
                ready: self.seconds("--ready-timeout", 15.0)?,
            },
        })
    }

    fn run(&self, env_device: Option<&str>, tty_root: &Path, dry: bool) -> Result<Outcome> {
        let command = self
            .command
            .map(|c| string(&c["name"]))
            .ok_or_else(|| Failure::invalid("Choose a command."))?;
        match command {
            "version" => Ok(Outcome::new(
                json!({"version": VERSION}),
                format!("nelko-p21 {VERSION}"),
            )),
            "schema" => Ok(Outcome::new(
                SCHEMA.clone(),
                format!("CLI schema {VERSION}. Run schema --json for the full contract."),
            )),
            "devices" if dry => Ok(Outcome::plan(
                "list_rfcomm_devices",
                "Would list bound RFCOMM devices.",
            )),
            "devices" => {
                let devices = transport::serial_nodes(tty_root);
                Ok(Outcome::new(
                    json!({"devices": devices.iter().map(transport::SerialNode::fields).collect::<Vec<_>>()}),
                    describe_nodes(&devices),
                ))
            }
            "doctor" if dry => Ok(Outcome::plan(
                "check_environment",
                "Would check the local environment.",
            )),
            "doctor" => {
                let available = transport::adapter_available();
                let devices = transport::serial_nodes(tty_root);
                let count = devices.iter().filter(|device| device.usable).count();
                let release =
                    std::fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
                let availability = if available {
                    "available"
                } else {
                    "unavailable"
                };
                Ok(Outcome::new(json!({
                    "macos_version": "not applicable", "bluetooth_framework_available": available,
                    "paired_p21_count": count,
                    "rfcomm_devices": devices.iter().map(transport::SerialNode::fields).collect::<Vec<_>>(),
                }), format!("Linux {}; Bluetooth adapter {availability}; usable RFCOMM devices: {count}.\n{}", release.trim(), describe_nodes(&devices))))
            }
            "preview" | "encode" => {
                let label = self.label()?;
                let output = self.path("--out")?;
                let bitmap = label.render()?;
                let verb = if dry { "Would write" } else { "Wrote" };
                if command == "preview" {
                    let png = bitmap.preview()?;
                    if !dry {
                        files::write_new(&output, &png, "render_failed")?;
                    }
                    Ok(Outcome::new(
                        json!({
                            "output":output, "png_bytes":png.len(), "width":WIDTH, "height":HEIGHT,
                        }),
                        format!("{verb} a 284 by 96 preview to {}.", output.display()),
                    ))
                } else {
                    let job = Job::new(bitmap);
                    if !dry {
                        files::write_new(&output, &job.bytes, "encode_failed")?;
                    }
                    let mut fields = job.fields();
                    fields.insert("output".into(), json!(output));
                    Ok(Outcome::new(
                        fields,
                        format!(
                            "{verb} {} job bytes to {}. SHA-256: {}",
                            job.bytes.len(),
                            output.display(),
                            job.hash()
                        ),
                    ))
                }
            }
            "status" => {
                let connection = self.connection(env_device, tty_root)?;
                if dry {
                    return Ok(Outcome::plan(
                        "query_readiness_and_battery",
                        "Would query status, roll, and battery over Bluetooth.",
                    ));
                }
                let (device, mut session) = connection.open()?;
                let mtu = session.mtu();
                let mut status = protocol::status(&mut session, connection.timing.ack)?;
                status.fields.insert("device".into(), device.fields());
                status.fields.insert("mtu".into(), json!(mtu));
                let mut outcome = Outcome::new(
                    status.fields,
                    format!("{}: {}", device.description(), status.summary),
                );
                outcome.warnings = status.warnings;
                Ok(outcome)
            }
            "battery" => {
                let connection = self.connection(env_device, tty_root)?;
                if dry {
                    return Ok(Outcome::plan(
                        "query_battery",
                        "Would query battery over Bluetooth.",
                    ));
                }
                let (_, mut session) = connection.open()?;
                let battery = protocol::battery(&mut session, connection.timing.ack)?;
                let condition = if battery["charging"] == true {
                    "charging; percentage is unreliable"
                } else {
                    "not charging"
                };
                let summary = format!("Battery: {}% ({condition}).", battery["percent"]);
                Ok(Outcome::new(battery, summary))
            }
            "config" => {
                let settings = self.settings()?;
                let connection = self.connection(env_device, tty_root)?;
                if dry {
                    let commands: Vec<_> = settings
                        .writes()
                        .map(|bytes| hex(&bytes))
                        .chain(std::iter::once(hex(protocol::CONFIG)))
                        .collect();
                    let action = if commands.len() == 1 {
                        "query_config"
                    } else {
                        "update_config"
                    };
                    return Ok(Outcome::new(
                        json!({"action":action,"state":"planned","commands_hex":commands}),
                        format!(
                            "Would send these commands over Bluetooth (hex):\n{}",
                            commands.join("\n")
                        ),
                    ));
                }
                let (_, mut session) = connection.open()?;
                let config = protocol::config(&mut session, &settings, connection.timing.ack)?;
                let timer = match config["auto_off_minutes"].as_u64() {
                    Some(0) => "never".into(),
                    Some(n) => format!("{n} minutes"),
                    None => "unknown".into(),
                };
                let beep = if config["beep"] == true { "on" } else { "off" };
                let summary = format!("Resolution: {} dpi\nHardware: {}\nFirmware: {}\nAuto-off: {timer} (code {})\nBeep: {beep}",
                    config["dpi"], string(&config["hardware_version"]), string(&config["firmware_version"]), config["auto_off_code"]);
                Ok(Outcome::new(config, summary))
            }
            "print" => {
                let label = self.label()?;
                let connection = self.connection(env_device, tty_root)?;
                let job = Job::new(label.render()?);
                if dry {
                    let mut fields = job.fields();
                    fields.insert("state".into(), json!("planned"));
                    return Ok(Outcome::new(
                        fields,
                        format!(
                            "Would submit {} job bytes. SHA-256: {}",
                            job.bytes.len(),
                            job.hash()
                        ),
                    ));
                }
                let (device, mut session) = connection.open()?;
                let mut fields = protocol::submit(&mut session, &job, &connection.timing, false)?;
                fields.insert("device".into(), device.fields());
                Ok(Outcome::new(
                    fields,
                    format!("{}: job acknowledged.", device.description()),
                ))
            }
            "print-batch" => {
                let maximum = match self.value("--max-count") {
                    None => 50,
                    Some(raw) => raw
                        .parse()
                        .ok()
                        .filter(|n| (1..=500).contains(n))
                        .ok_or_else(|| {
                            Failure::invalid("--max-count must be an integer from 1 to 500.")
                        })?,
                };
                batch(
                    &self.path("--file")?,
                    maximum,
                    self.connection(env_device, tty_root)?,
                    dry,
                )
            }
            _ => Err(Failure::new("internal", "Unexpected CLI failure.")),
        }
    }
}

struct Connection<'a> {
    path: Option<&'a Path>,
    tty_root: &'a Path,
    confirmed: bool,
    open_timeout: Duration,
    timing: Timing,
}

impl Connection<'_> {
    fn open(&self) -> Result<(transport::Device, transport::Stream)> {
        transport::connect(self.tty_root, self.path, self.confirmed, self.open_timeout)
    }
}

fn describe_nodes(devices: &[transport::SerialNode]) -> String {
    if devices.is_empty() {
        return "No bound RFCOMM devices.".into();
    }
    devices
        .iter()
        .map(transport::SerialNode::description)
        .collect::<Vec<_>>()
        .join("\n")
}

fn batch(path: &Path, maximum: usize, connection: Connection<'_>, dry: bool) -> Result<Outcome> {
    let (mut index, mut results) = (1, Vec::new());
    let mut execute = || {
        let jobs = files::prepare_batch(path, maximum, &mut index)?;
        if dry {
            let mut lines = vec![format!("Would submit {} jobs in one session.", jobs.len())];
            for (position, job) in jobs.iter().enumerate() {
                let mut result = job.fields();
                result.insert("index".into(), json!(position + 1));
                result.insert("state".into(), json!("planned"));
                results.push(result);
                lines.push(format!(
                    "{}: {} job bytes. SHA-256: {}",
                    position + 1,
                    job.bytes.len(),
                    job.hash()
                ));
            }
            return Ok(Outcome::new(
                json!({"jobs":results, "planned_count":jobs.len()}),
                lines.join("\n"),
            ));
        }
        index = 1;
        let (device, mut session) = connection.open()?;
        for job in &jobs {
            let mut result = protocol::submit(&mut session, job, &connection.timing, index > 1)?;
            result.insert("index".into(), json!(index));
            results.push(result);
            index += 1;
        }
        Ok(Outcome::new(
            json!({"jobs":results, "completed_count":results.len(), "device":device.fields()}),
            format!(
                "{}: {} jobs acknowledged.",
                device.description(),
                results.len()
            ),
        ))
    };
    execute().map_err(|mut failure: Failure| {
        failure.details.extend(fields(json!({
            "stopped_at":index, "completed_count":results.len(), "completed_jobs":results,
            "failed_job_may_have_printed":failure.may_have_printed,
        })));
        failure.may_have_printed |= !results.is_empty();
        failure
    })
}

fn array(value: &Value) -> &[Value] {
    value.as_array().expect("schema array")
}
fn string(value: &Value) -> &str {
    value.as_str().expect("contract string")
}
fn commands() -> &'static [Value] {
    array(&SCHEMA["commands"])
}
fn globals() -> &'static [Value] {
    array(&SCHEMA["global_flags"])
}
fn command_flags(command: &Value) -> &[Value] {
    array(&command["flags"])
}
fn aliases(command: &Value) -> &[Value] {
    command["aliases"].as_array().map_or(&[], Vec::as_slice)
}
fn flag_name(flag: &Value) -> &str {
    string(&flag["names"][0])
}

fn help(command: Option<&Value>) -> String {
    let options = globals()
        .iter()
        .chain(command.into_iter().flat_map(command_flags))
        .map(|f| {
            let names = array(&f["names"])
                .iter()
                .map(string)
                .collect::<Vec<_>>()
                .join(", ");
            let value = f["value"]
                .as_str()
                .map_or_else(String::new, |v| format!(" {v}"));
            format!("  {names}{value}\n      {}", string(&f["description"]))
        })
        .collect::<Vec<_>>()
        .join("\n");
    if let Some(command) = command {
        format!(
            "Usage: nelko-p21 {} [options]\n\n{}\n\nOptions:\n{options}",
            string(&command["name"]),
            string(&command["description"])
        )
    } else {
        let commands = commands()
            .iter()
            .map(|c| {
                let names = std::iter::once(&c["name"])
                    .chain(aliases(c))
                    .map(string)
                    .collect::<Vec<_>>()
                    .join(", ");
                format!("  {names}\t{}", string(&c["description"]))
            })
            .collect::<Vec<_>>()
            .join("\n");
        format!("Usage: nelko-p21 COMMAND [options]\n\nCommands:\n{commands}\n  help [COMMAND]\n\nGlobal options:\n{options}")
    }
}

fn json_text(mut value: Value) -> String {
    sanitize_json(&mut value);
    value.to_string()
}

fn tsv(value: &str) -> String {
    let mut output = String::new();
    for c in redact(value).chars() {
        match c {
            '\\' => output.push_str("\\\\"),
            '\t' => output.push_str("\\t"),
            '\n' => output.push_str("\\n"),
            '\r' => output.push_str("\\r"),
            _ => output.push(if terminal_control(c) { ' ' } else { c }),
        }
    }
    output
}

pub fn run(
    args: &[String],
    env_device: Option<&str>,
    tty_root: &Path,
    stdout_terminal: bool,
    stderr_terminal: bool,
) -> Reply {
    let (invocation, invalid) = Invocation::parse(args);
    let mode = if invocation.has("--json") {
        Mode::Json
    } else if invocation.has("--plain") {
        Mode::Plain
    } else if stdout_terminal {
        Mode::Human
    } else {
        Mode::Json
    };
    let color = invocation.value("--color").unwrap_or("auto");
    let colored = |is_terminal| color == "always" || (color == "auto" && is_terminal);
    let dry = invocation.has("--dry-run");
    let operation = invocation
        .command
        .map_or("p21.cli", |c| string(&c["operation"]));
    let outcome = match invalid {
        Some(error) => Err(error),
        None => invocation.validate(color).and_then(|()| {
            if invocation.help || invocation.has("--help") || args.is_empty() {
                let help = help(invocation.command);
                Ok(Outcome::new(json!({"help":help}), help))
            } else {
                invocation.run(env_device, tty_root, dry)
            }
        }),
    };
    match outcome {
        Ok(mut result) => {
            let mut stderr = String::new();
            let stdout = match mode {
                Mode::Json if invocation.has("--results-only") => json_text(json!(result.fields)),
                Mode::Json => json_text(json!({
                    "ok":true, "operation":operation, "dry_run":dry, "result":result.fields, "warnings":result.warnings,
                })),
                Mode::Plain => {
                    if operation == "p21.status" {
                        for key in ["status", "roll"] {
                            if let Some(Value::Object(children)) = result.fields.remove(key) {
                                result.fields.extend(
                                    children
                                        .into_iter()
                                        .map(|(name, v)| (format!("{key}.{name}"), v)),
                                );
                            }
                        }
                    }
                    for warning in result.warnings {
                        stderr.push_str(&format!("warning\t{}\n", tsv(&warning)));
                    }
                    result
                        .fields
                        .into_iter()
                        .map(|(key, value)| {
                            let value = match value {
                                Value::String(s) => tsv(&s),
                                v => json_text(v),
                            };
                            format!("{key}\t{value}")
                        })
                        .collect::<Vec<_>>()
                        .join("\n")
                }
                Mode::Human => {
                    for warning in result.warnings {
                        stderr.push_str(&format!("Warning: {}\n", terminal_safe(&warning)));
                    }
                    let human = result
                        .human
                        .split('\n')
                        .map(terminal_safe)
                        .collect::<Vec<_>>()
                        .join("\n");
                    if colored(stdout_terminal) {
                        format!("\x1b[1m{human}\x1b[0m")
                    } else {
                        human
                    }
                }
            };
            Reply {
                stdout: stdout + "\n",
                stderr,
                exit: 0,
            }
        }
        Err(error) => {
            let (stdout, stderr) = match mode {
                Mode::Json => (
                    json_text(json!({"ok":false,"operation":operation,"error":error.json()}))
                        + "\n",
                    String::new(),
                ),
                Mode::Plain => (
                    String::new(),
                    format!("error\t{}\n", json_text(error.json())),
                ),
                Mode::Human => {
                    let mut reason = error.message.clone();
                    if let Some(Value::Array(candidates)) = error.details.get("candidates") {
                        let choices = candidates
                            .iter()
                            .map(|c| format!("{} ({})", string(&c["name"]), string(&c["id"])))
                            .collect::<Vec<_>>()
                            .join(", ");
                        if !choices.is_empty() {
                            reason.push_str(&format!(" Candidates: {choices}."));
                        }
                    }
                    if let (Some(index), Some(count)) = (
                        error.details.get("stopped_at"),
                        error.details.get("completed_count"),
                    ) {
                        reason.push_str(&format!(" Stopped at job {index}; {count} acknowledged."));
                    }
                    let code = error.code;
                    let code = if colored(stderr_terminal) {
                        format!("\x1b[31m{code}\x1b[0m")
                    } else {
                        code.into()
                    };
                    (
                        String::new(),
                        format!("{code}: {} {}\n", terminal_safe(&reason), error.hint()),
                    )
                }
            };
            Reply {
                stdout,
                stderr,
                exit: error.exit(),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn redactable_token() -> String {
        (0..12)
            .map(|n| char::from_digit((n % 16) as u32, 16).expect("hex digit"))
            .collect()
    }

    #[test]
    fn tsv_escapes_backslash_tab_newline_and_carriage_return() {
        assert_eq!(tsv("x\\\t\n\rz"), r"x\\\t\n\rz");
    }

    #[test]
    fn tsv_replaces_terminal_controls_and_applies_redaction() {
        let token = redactable_token();
        let input = format!("pre{}post {}", '\u{200b}', token);
        let output = tsv(&input);
        assert_eq!(output, "pre post [redacted]");
        assert!(!output.contains(&token));
    }

    #[test]
    fn help_for_all_commands_lists_usage_and_aliases() {
        let output = help(None);
        assert!(output.contains("Usage: nelko-p21 COMMAND [options]"));
        assert!(output.contains("\nCommands:\n"));
        assert!(output.contains("\n  help [COMMAND]\n"));

        let command_with_alias = commands()
            .iter()
            .find(|command| !aliases(command).is_empty())
            .expect("command with alias in schema");
        let command_name = string(&command_with_alias["name"]);
        let alias_name = string(&aliases(command_with_alias)[0]);
        assert!(output.contains(command_name));
        assert!(output.contains(alias_name));
    }

    #[test]
    fn help_for_specific_command_includes_usage_and_options() {
        let command = commands()
            .iter()
            .find(|command| !command_flags(command).is_empty())
            .expect("command with command-specific flags");
        let name = string(&command["name"]);
        let description = string(&command["description"]);

        let output = help(Some(command));
        assert!(output.contains(&format!("Usage: nelko-p21 {name} [options]")));
        assert!(output.contains(description));
        assert!(output.contains("\nOptions:\n"));

        let flag = &command_flags(command)[0];
        let first_flag_name = string(&flag["names"][0]);
        assert!(output.contains(first_flag_name));
    }

    #[test]
    fn json_text_sanitizes_nested_strings() {
        let token = redactable_token();
        let text = json_text(json!({
            "outer": token,
            "nested": {
                "values": ["safe", redactable_token()]
            }
        }));

        let parsed: Value = serde_json::from_str(&text).expect("valid json");
        assert_eq!(parsed["outer"], "[redacted]");
        assert_eq!(parsed["nested"]["values"][0], "safe");
        assert_eq!(parsed["nested"]["values"][1], "[redacted]");
    }
}
