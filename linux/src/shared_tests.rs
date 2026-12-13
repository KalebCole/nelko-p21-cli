use crate::cli;
use crate::contract::{hex, unhex};
use crate::protocol::{self, Settings};
use crate::replies::{self, Response};
use serde_json::{json, Value};
use std::fs::File;
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::symlink;
use std::time::{Duration, Instant};

fn fixture(bytes: &str) -> Value {
    serde_json::from_str(bytes).unwrap()
}

fn run(args: &[String], device: Option<&str>) -> cli::Reply {
    let root = tempfile::tempdir().unwrap();
    cli::run(args, device, root.path(), false, false)
}

#[test]
fn shared_schema_matches_and_all_commands_have_help() {
    let schema = fixture(include_str!("../../contract/fixtures/schema.json"));
    let reply = run(&["schema".into(), "--results-only".into()], None);
    assert_eq!(reply.exit, 0);
    assert_eq!(fixture(&reply.stdout), schema);
    for command in schema["commands"].as_array().unwrap() {
        let name = command["name"].as_str().unwrap();
        let reply = run(&[name.into(), "--help".into()], None);
        let got = fixture(&reply.stdout);
        assert!(got["result"]["help"]
            .as_str()
            .unwrap()
            .starts_with(&format!("Usage: nelko-p21 {name} ")));
    }
}

#[test]
fn shared_command_bytes_match_protocol() {
    let expected = fixture(include_str!("../../contract/fixtures/commands.json"));
    for (name, bytes) in [
        ("readiness", protocol::READINESS),
        ("status", protocol::STATUS),
        ("roll", protocol::ROLL),
        ("battery", protocol::BATTERY),
        ("config", protocol::CONFIG),
    ] {
        assert_eq!(hex(bytes), expected[name]);
    }
    for (code, minutes) in replies::TIMERS.into_iter().enumerate() {
        let writes = Settings {
            timer: Some(code as u8),
            beep: None,
        };
        assert_eq!(
            hex(&writes.writes().next().unwrap()),
            expected[format!("timer_{minutes}")]
        );
    }
    for (beep, name) in [(true, "beep_on"), (false, "beep_off")] {
        let writes = Settings {
            timer: None,
            beep: Some(beep),
        };
        assert_eq!(hex(&writes.writes().next().unwrap()), expected[name]);
    }
}

#[test]
fn shared_reply_decoders_match_full_fields_and_errors() {
    let cases = fixture(include_str!("../../contract/fixtures/replies.json"));
    for case in cases.as_array().unwrap() {
        let reply = Response {
            bytes: unhex(case["hex"].as_str().unwrap()),
            truncated: case["truncated"] == true,
        };
        let outcome = match case["decoder"].as_str().unwrap() {
            "status" => replies::status(&reply)
                .map(|raw| json!({"raw":raw,"name":replies::status_name(raw)})),
            "roll" => replies::roll(&reply)
                .map(|(raw, roll)| json!({"status":replies::status_name(raw),"roll":roll})),
            "config" => replies::config(&reply),
            "battery" => replies::battery(&reply),
            _ => panic!("unknown decoder"),
        };
        let name = &case["name"];
        match outcome {
            Ok(value) => assert_eq!(value, case["result"], "{name}"),
            Err(error) => {
                assert_eq!(error.exit(), 6, "{name}");
                assert_eq!(error.json(), case["error"], "{name}");
            }
        }
    }
}

#[test]
fn shared_cli_envelopes_and_exit_codes() {
    let cases = fixture(include_str!("../../contract/fixtures/cli.json"));
    for case in cases.as_array().unwrap() {
        let args: Vec<_> = case["args"]
            .as_array()
            .unwrap()
            .iter()
            .map(|arg| arg.as_str().unwrap().to_owned())
            .collect();
        let reply = match case.get("replies") {
            None => run(&args, None),
            Some(replies) => {
                let mut expected = match args[0].as_str() {
                    "status" => vec![protocol::STATUS.to_vec(), protocol::ROLL.to_vec()],
                    "battery" => vec![protocol::BATTERY.to_vec()],
                    "config" if args.iter().any(|arg| arg == "--beep") => {
                        vec![b"BEEP \0\r\n".to_vec(), protocol::CONFIG.to_vec()]
                    }
                    "config" => vec![protocol::CONFIG.to_vec()],
                    "print" => {
                        let bitmap =
                            crate::raster::Bitmap::from_text(&["Shared fixture".into()]).unwrap();
                        vec![protocol::READINESS.to_vec(), bitmap.encode()]
                    }
                    _ => panic!("unknown fixture command"),
                };
                let replies: Vec<_> = replies
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|r| unhex(r.as_str().unwrap()))
                    .collect();
                if args[0] == "status" && replies.is_empty() {
                    expected.truncate(1);
                }
                with_printer(&args, expected, replies)
            }
        };
        assert_eq!(reply.exit, case["exit"], "{args:?}");
        assert_eq!(reply.stderr, "", "{args:?}");
        let expected_json = case.get("linux_json").unwrap_or(&case["json"]);
        assert_eq!(&fixture(&reply.stdout), expected_json, "{args:?}");
    }
}

#[test]
fn default_serial_path_sends_one_exact_golden_job_and_reads_fragmented_ack() {
    let expected = include_bytes!("../../contract/fixtures/label.p21");
    let png = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../contract/fixtures/label.png"
    );
    let args = ["print", "--png", png, "--yes", "--no-input"].map(str::to_owned);
    let ack: Vec<_> = (0..16).collect();
    let reply = tty_exchange(
        vec![protocol::READINESS.to_vec(), expected.to_vec()],
        vec![vec![0], ack.clone()],
        Duration::ZERO,
        |tty| {
            let root = tempfile::tempdir().unwrap();
            symlink(tty, root.path().join("rfcomm0")).unwrap();
            cli::run(&args, None, root.path(), false, false)
        },
    );
    assert_eq!(reply.exit, 0);
    let result = fixture(&reply.stdout);
    assert_eq!(result["result"]["ack_hex"], hex(&ack));
    assert_eq!(result["result"]["state"], "acknowledged");
    assert_eq!(
        result["result"]["sha256"],
        crate::contract::sha256(expected)
    );
}

#[test]
fn batch_stops_at_preflight_error_then_encodes_relative_png_in_a_plan() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("batch.ndjson");
    let png = include_bytes!("../../contract/fixtures/label.png");
    std::fs::write(temp.path().join("label.png"), png).unwrap();
    let args = [
        "print-batch",
        "--file",
        path.to_str().unwrap(),
        "--dry-run",
        "--ack-timeout",
        "2.5",
        "--acl-timeout",
        "1",
    ]
    .map(str::to_owned);
    std::fs::write(
        &path,
        "{\"png\":\"label.png\"}\r\n{\"text\":[\"Second\"]}\r\n",
    )
    .unwrap();
    let reply = run(&args, None);
    assert_eq!(reply.exit, 0);
    let result = fixture(&reply.stdout);
    assert_eq!(result["result"]["planned_count"], 2);
    assert_eq!(
        result["result"]["jobs"][0]["sha256"],
        crate::contract::sha256(include_bytes!("../../contract/fixtures/label.p21"))
    );
    std::fs::write(
        &path,
        "{\"png\":\"label.png\"}\n{\"png\":\"missing.png\"}\n",
    )
    .unwrap();
    let reply = run(&args, None);
    assert_eq!(reply.exit, 2);
    assert_eq!(fixture(&reply.stdout)["error"]["details"]["stopped_at"], 2);
}

#[test]
fn encode_is_exclusive_and_dry_run_does_not_create_files() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("job.p21");
    let args = ["encode", "--text", "Hello", "--out", path.to_str().unwrap()].map(str::to_owned);
    assert_eq!(
        run(&[args.as_slice(), &["--dry-run".into()]].concat(), None).exit,
        0
    );
    assert!(!path.exists());
    assert_eq!(run(&args, None).exit, 0);
    let original = std::fs::read(&path).unwrap();
    let reply = run(&args, None);
    assert_eq!(reply.exit, 5);
    assert_eq!(fixture(&reply.stdout)["error"]["code"], "output_conflict");
    assert_eq!(std::fs::read(&path).unwrap(), original);
}

// Exercise the real tty open, poll, IO, and CLI without a Bluetooth adapter.
fn with_printer(args: &[String], expected: Vec<Vec<u8>>, replies: Vec<Vec<u8>>) -> cli::Reply {
    with_delayed_printer(args, expected, replies, Duration::ZERO)
}

fn with_delayed_printer(
    args: &[String],
    expected: Vec<Vec<u8>>,
    replies: Vec<Vec<u8>>,
    first_reply_delay: Duration,
) -> cli::Reply {
    tty_exchange(expected, replies, first_reply_delay, |path| {
        run(args, Some(path))
    })
}

fn pseudo_terminal() -> (File, File, String) {
    let (mut master, mut slave) = (-1, -1);
    // SAFETY: openpty receives two valid out pointers; optional parameters are null.
    assert_eq!(
        unsafe {
            libc::openpty(
                &mut master,
                &mut slave,
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        },
        0
    );
    // SAFETY: openpty returned two new, distinct descriptors.
    let (master, slave) = unsafe { (File::from_raw_fd(master), File::from_raw_fd(slave)) };
    let mut name = [0; 256];
    // SAFETY: name points to 256 writable bytes and slave still owns the fd.
    assert_eq!(
        unsafe { libc::ttyname_r(slave.as_raw_fd(), name.as_mut_ptr(), name.len()) },
        0
    );
    // SAFETY: ttyname_r provided a NUL-terminated path on success.
    let path = unsafe { std::ffi::CStr::from_ptr(name.as_ptr()) }
        .to_str()
        .unwrap()
        .to_owned();
    (master, slave, path)
}

fn tty_exchange(
    expected: Vec<Vec<u8>>,
    replies: Vec<Vec<u8>>,
    first_reply_delay: Duration,
    invoke: impl FnOnce(&str) -> cli::Reply,
) -> cli::Reply {
    let (mut master, _slave, path) = pseudo_terminal();
    let server = std::thread::spawn(move || {
        for (i, request) in expected.iter().enumerate() {
            let mut received = vec![0; request.len()];
            let mut offset = 0;
            while offset < received.len() {
                let mut descriptor = libc::pollfd {
                    fd: master.as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                };
                // SAFETY: descriptor points to one initialized pollfd.
                assert!(
                    unsafe { libc::poll(&mut descriptor, 1, 5000) } > 0,
                    "request timed out"
                );
                let count = master.read(&mut received[offset..]).unwrap();
                assert_ne!(count, 0);
                offset += count;
            }
            assert!(received == *request, "wire request differs at step {i}");
            if let Some(reply) = replies.get(i) {
                if i == 0 && !first_reply_delay.is_zero() {
                    std::thread::sleep(first_reply_delay);
                }
                for chunk in reply.chunks(4) {
                    master.write_all(chunk).unwrap();
                    std::thread::sleep(Duration::from_millis(5));
                }
            }
        }
        master
    });
    let outcome = invoke(&path);
    let mut master = server.join().unwrap();
    let mut descriptor = libc::pollfd {
        fd: master.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: descriptor points to one initialized pollfd; the slave is open.
    if unsafe { libc::poll(&mut descriptor, 1, 0) } > 0 && descriptor.revents & libc::POLLIN != 0 {
        assert_eq!(
            master.read(&mut [0]).unwrap(),
            0,
            "unexpected retry or resend"
        );
    }
    outcome
}

#[test]
fn devices_and_doctor_report_none_one_and_multiple_rfcomm_nodes() {
    let root = tempfile::tempdir().unwrap();
    let default = root.path().join("rfcomm0");
    let other = root.path().join("rfcomm2");
    let (_master, _slave, tty) = pseudo_terminal();
    let diagnostics = |command| {
        let args = [command, "--json", "--results-only"].map(str::to_owned);
        let reply = cli::run(&args, None, root.path(), false, false);
        assert_eq!(reply.exit, 0);
        fixture(&reply.stdout)
    };

    assert_eq!(diagnostics("devices"), json!({"devices": []}));
    assert_eq!(
        diagnostics("doctor"),
        json!({
            "macos_version": "not applicable", "rfcomm_devices": [], "paired_p21_count": 0,
            "bluetooth_framework_available": crate::transport::adapter_available(),
        })
    );

    symlink(tty, &default).unwrap();
    let listed = diagnostics("devices");
    let nodes = listed["devices"].as_array().unwrap();
    assert_eq!(nodes.len(), 1);
    assert_eq!(nodes[0]["path"], json!(default));
    assert_eq!(nodes[0]["name"], "RFCOMM serial");
    assert_eq!(
        nodes[0]["id"],
        &crate::contract::sha256(default.as_os_str().as_encoded_bytes())[..8]
    );
    assert_eq!(nodes[0]["usable"], true);

    std::fs::write(&other, []).unwrap();
    std::fs::write(root.path().join("unrelated"), []).unwrap();
    symlink(root.path().join("missing"), root.path().join("rfcomm3")).unwrap();
    let listed = diagnostics("devices");
    let nodes = listed["devices"].as_array().unwrap();
    assert_eq!(nodes.len(), 2);
    assert_eq!(nodes[0]["path"], json!(default));
    assert_eq!(nodes[1]["path"], json!(other));
    assert_eq!(nodes[1]["usable"], false);
    let doctor = diagnostics("doctor");
    assert_eq!(doctor["rfcomm_devices"], listed["devices"]);
    assert_eq!(doctor["paired_p21_count"], 1);
}

#[test]
fn missing_default_tty_explains_setup_without_selecting_another_node() {
    let root = tempfile::tempdir().unwrap();
    let (_master, _slave, tty) = pseudo_terminal();
    symlink(tty, root.path().join("rfcomm1")).unwrap();
    let args = ["status", "--yes", "--json"].map(str::to_owned);
    let reply = cli::run(&args, None, root.path(), false, false);
    assert_eq!(reply.exit, 6);
    assert_eq!(
        fixture(&reply.stdout),
        json!({
            "ok": false, "operation": "p21.status",
            "error": {
                "code": "device_not_found", "message": "The default RFCOMM device /dev/rfcomm0 is missing.",
                "hint": "Pair the P21 with bluetoothctl, then run: sudo rfcomm bind 0 <P21_ADDRESS> 1",
                "retryable": false, "job_may_have_printed": false,
            },
        })
    );
}

#[test]
fn explicit_path_overrides_environment_which_overrides_default() {
    let root = tempfile::tempdir().unwrap();
    let default = root.path().join("rfcomm0");
    let missing = root.path().join("rfcomm1");
    let (_master, _slave, tty) = pseudo_terminal();
    let args = ["battery", "--yes", "--ack-timeout", "0.05"].map(str::to_owned);
    std::fs::write(default, []).unwrap();
    let run_args = |args: &[String], env_device| {
        let reply = cli::run(args, env_device, root.path(), false, false);
        fixture(&reply.stdout)["error"]["code"].clone()
    };
    assert_eq!(run_args(&args, Some(&tty)), "reply_timeout");
    let with_flag = [args.as_slice(), &["--device".into(), tty.clone()]].concat();
    assert_eq!(run_args(&with_flag, missing.to_str()), "reply_timeout");
    let with_invalid_flag = [args.as_slice(), &["--device".into(), "rfcomm0".into()]].concat();
    assert_eq!(run_args(&with_invalid_flag, Some(&tty)), "invalid_request");
    assert_eq!(run_args(&args, None), "transport_open_failed");
}

#[test]
fn status_over_tty_accepts_delayed_reply_and_expands_plain_fields() {
    let replies = fixture(include_str!("../../contract/fixtures/replies.json"));
    let roll = replies
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["name"] == "stock tag")
        .unwrap();
    let commands = vec![
        protocol::STATUS.to_vec(),
        protocol::ROLL.to_vec(),
        protocol::BATTERY.to_vec(),
    ];
    let device_bytes = vec![
        vec![0],
        unhex(roll["hex"].as_str().unwrap()),
        b"BATTERY \x57\0\r\n".to_vec(),
    ];
    let args = ["status", "--yes", "--plain", "--color", "always"].map(str::to_owned);
    let reply = with_delayed_printer(&args, commands, device_bytes, Duration::from_millis(1500));
    assert_eq!(reply.exit, 0);
    assert!(reply.stdout.contains("status.name\tREADY\n"));
    assert!(reply.stdout.contains("roll.label_length_mm\t40\n"));
    assert!(reply.stdout.contains("battery\t{"));
    assert!(!reply.stdout.contains('\x1b'));
    assert!(reply.stderr.is_empty());
}

#[test]
fn silent_status_over_tty_reports_retryable_timeout() {
    let args = [
        "status",
        "--yes",
        "--json",
        "--ack-timeout",
        "0.05",
        "--acl-timeout",
        "1",
    ]
    .map(str::to_owned);
    let started = Instant::now();
    let reply = with_printer(&args, vec![protocol::STATUS.to_vec()], vec![]);
    assert!(
        started.elapsed() < Duration::from_secs(5),
        "ignored --ack-timeout"
    );
    assert_eq!(reply.exit, 6);
    let error = &fixture(&reply.stdout)["error"];
    assert_eq!(error["code"], "reply_timeout");
    assert_eq!(error["retryable"], true);
    assert_eq!(error["job_may_have_printed"], false);
}
