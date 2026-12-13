<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.svg">
    <img alt="nelko-p21 v0.0.4 for macOS and Linux: a JSON-first command line for the Nelko P21 thermal label printer. A label reading Equipment and Shelf 3 feeds out from under a terminal showing a print command and its acknowledged JSON result." src="docs/assets/hero-light.svg" width="100%">
  </picture>
</p>

`nelko-p21` prepares and submits 14 × 40 mm labels to a Nelko P21 from macOS or Linux. Every command speaks a stable JSON envelope, every failure says whether the job may have printed, and nothing opens Bluetooth unless you say `--yes`.

A successful submission means the printer returned an acknowledgement. It does not confirm paper output.

[Platforms](#platforms) · [Quick start](#quick-start) · [For agents](#for-agents) · [Commands](#commands) · [Exit codes](#exit-codes) · [Architecture](#architecture) · [Limitations](#limitations)

## Platforms

v0.0.4 has two implementations of one contract. They have the same commands, flags, JSON envelopes, error codes, and exit codes, and both are tested against the same fixtures in [contract/](contract/README.md).

| | macOS | Linux |
| --- | --- | --- |
| Code | Swift | Rust, in `linux/` |
| Needs | macOS 13+, Swift 5.9+ | Stable Rust |
| Transport | IOBluetooth RFCOMM | Kernel RFCOMM socket, or a tty |
| Text | CoreText | ASCII bitmap font |
| Real P21 | Verified in prototype runs | One print over `/dev/rfcomm0`; direct socket unverified |

Both use RFCOMM channel 1. Linux needs a Bluetooth adapter with kernel RFCOMM support. It reads known and connected printers with `bluetoothctl` and opens an `AF_BLUETOOTH` RFCOMM socket directly. A bound serial tty such as `--device /dev/rfcomm0` also works.

Windows is not supported. Build v0.0.4 from source. CI also builds a static x86-64 musl binary for Linux. That binary is not published.

## Quick start

### macOS

Use macOS 13 or later and Swift 5.9 or later. The package has no third-party dependencies.

```sh
swift build -c release
./.build/release/nelko-p21 version
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/nelko-p21 "$HOME/.local/bin/nelko-p21"
```

Add `$HOME/.local/bin` to your `PATH` to run `nelko-p21` directly. Pair the P21 once in macOS Bluetooth settings before using a live command.

### Linux

With a current stable Rust toolchain, build from the repository root:

```sh
cargo build --manifest-path linux/Cargo.toml --release --locked
mkdir -p "$HOME/.local/bin"
install -m 755 linux/target/release/nelko-p21 "$HOME/.local/bin/nelko-p21"
```

For a static x86-64 binary that needs no system C library, build on a Linux host:

```sh
rustup target add x86_64-unknown-linux-musl
CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld \
  cargo build --manifest-path linux/Cargo.toml --release --locked --target x86_64-unknown-linux-musl
file linux/target/x86_64-unknown-linux-musl/release/nelko-p21
```

Power on the printer and make it visible in your system Bluetooth settings, then run `nelko-p21 devices --json`. A P21 can pair without bonding and may disappear from BlueZ after disconnecting. If the list is empty, use your system Bluetooth settings to rediscover the printer. Use `nelko-p21 status --yes --json` when one P21 is listed. If more than one appears, pick one by its opaque ID:

```sh
nelko-p21 status --device '<opaque ID>' --yes --json
```

The direct socket path needs no `rfcomm bind` and still needs a hardware retest. To use a serial tty, bind channel 1 with your system's `rfcomm` utility. Supply the printer address privately as `P21_ADDRESS`. Binding may need administrator privileges, and the CLI needs read and write access to the tty (often the `dialout` or `uucp` group).

```sh
sudo rfcomm bind 0 "$P21_ADDRESS" 1
nelko-p21 status --device /dev/rfcomm0 --yes --json
sudo rfcomm release 0
```

An absolute tty path works without `bluetoothctl` and without a detected adapter. Set `NELKO_P21_DEVICE=/dev/rfcomm0` to reuse it across commands.

### Try it offline

These three commands never touch Bluetooth, on either platform:

```sh
nelko-p21 print --text "Equipment" --text "Shelf 3" --dry-run --json
nelko-p21 preview --text "Shelf 3" --out shelf-preview.png
nelko-p21 encode --png shelf-preview.png --out shelf.p21 --json
```

Before a first live print, follow the [live acceptance checklist](docs/live-acceptance.md).

## For agents

Output is JSON by default whenever stdout is not a terminal. Add `--json` to force it, or `--plain` for sorted TSV. Failures use the same envelope, so a caller can always parse stdout and branch on `error.code`.

**Plan first.** `--dry-run` renders and encodes exactly the bytes a real submission would send, then reports them.

```json
{
  "dry_run": true,
  "ok": true,
  "operation": "p21.print",
  "result": {
    "job_bytes": 3515,
    "sha256": "<job SHA-256>",
    "state": "planned"
  },
  "warnings": []
}
```

**Then commit.** Add `--yes` to open Bluetooth and submit.

```json
{
  "dry_run": false,
  "ok": true,
  "operation": "p21.print",
  "result": {
    "ack_bytes": 16,
    "ack_hex": "<16 bytes, hex>",
    "device": {
      "id": "<opaque ID>",
      "name": "P21"
    },
    "job_bytes": 3515,
    "printer_acknowledged": true,
    "sha256": "<job SHA-256>",
    "state": "acknowledged"
  },
  "warnings": []
}
```

**Read the failure.** Every error carries `code`, `message`, `hint`, `retryable`, and `job_may_have_printed`.

```json
{
  "error": {
    "code": "ack_timeout",
    "hint": "Inspect the printer for possible output before resubmitting.",
    "job_may_have_printed": true,
    "message": "No acknowledgement bytes arrived after the job write.",
    "retryable": false
  },
  "ok": false,
  "operation": "p21.print"
}
```

The examples are pretty-printed. The CLI writes one compact line with sorted keys.

### Guardrails

- **`--yes`**: `status`, `battery`, `config`, `print`, and `print-batch` refuse to open Bluetooth without it. The refusal is `confirmation_required`, exit 4. The other commands never connect.
- **`--dry-run`**: describes the action without opening Bluetooth or writing files. Local validation can still fail.
- **`--no-input`**: never prompts. This is already the default.
- **`job_may_have_printed`**: true when a job write was attempted and the outcome is uncertain. Look at the printer before you act.
- **`retryable`**: true only when a manual retry is reasonable after you fix a pre-job condition. Never true once a job may have printed.
- **No resend**: the CLI never automatically resends a job.

For machine-readable metadata, run `nelko-p21 schema --json --results-only`. It lists commands, flags, limits, errors, and exit codes.

## Commands

All eleven commands exist on both platforms.

| Command | Result |
| --- | --- |
| `version`, `--version` | CLI version |
| `schema` | Machine-readable command, flag, and error catalog |
| `devices` | P21 candidates by name and opaque ID. Paired on macOS, known or connected on Linux. No scan or connection |
| `status` | Decoded printer status and roll details, plus the original readiness and raw battery fields |
| `battery` | Charge percentage, charging state, and whether the percentage is meaningful |
| `config` | Printer configuration, with optional auto-off and beep settings and read-back |
| `preview` | Local 284 × 96 monochrome PNG |
| `encode` | Local P21 job file, byte count, and SHA-256 |
| `print` | One job submission and its acknowledgement |
| `print-batch` | Acknowledgements for a bounded NDJSON batch, stopping at the first failure |
| `doctor` | Platform diagnostics, Bluetooth transport availability, and P21 candidate count. No connection |

Global options work before or after the command:

| Option | Behavior |
| --- | --- |
| `-j`, `--json` | One JSON document on stdout, including on failure |
| `-p`, `--plain` | TSV on stdout without color. Mutually exclusive with `--json` |
| `-n`, `--dry-run` | Describe the operation without opening Bluetooth or writing files |
| `--results-only` | With JSON, return only the result object on success. Failure envelopes are unchanged |
| `--no-input` | Never prompt |
| `--color auto\|always\|never` | ANSI color in human mode only |
| `-h`, `--help` | Show help. `nelko-p21 help COMMAND` works too |

Options that belong to specific commands:

| Option | Used by, and what it does |
| --- | --- |
| `--text LINE` | `preview`, `encode`, `print`. Repeat 1 to 8 times. Exclusive with `--png` |
| `--png FILE` | `preview`, `encode`, `print`. Static PNG. Exclusive with `--text` |
| `--out FILE` | `preview`, `encode`. A new path. Existing files are never overwritten |
| `--file FILE` | `print-batch`. NDJSON batch input |
| `--max-count COUNT` | `print-batch`. 1 to 500, default 50 |
| `--yes` | `status`, `battery`, `config`, `print`, `print-batch`. Authorizes opening Bluetooth for this run |
| `--device SELECTOR` | Same commands as `--yes`. Exact name, opaque ID, or address (input only). On Linux, also an absolute tty path such as `/dev/rfcomm0`. Overrides `NELKO_P21_DEVICE` |
| `--acl-timeout SECONDS` | Same commands as `--yes`. Sets the open retry window and Linux socket connect deadline. Default 5 |
| `--timeout 0\|15\|30\|60` | `config`. Auto-off timer in minutes, with 0 for never |
| `--beep on\|off` | `config`. Enable or disable the printer beep |
| `--ack-timeout SECONDS` | Same commands as `--yes`. Wait for the first query reply or job acknowledgement byte. Default 3 on macOS, 10 on Linux |
| `--ready-timeout SECONDS` | `print-batch`. Readiness polling budget between jobs. Default 15 |

Connection and reply timeout flags accept 0.05 to 60 seconds. The `config --timeout` setting uses minutes. A required query reply with no bytes returns `reply_timeout`; a read-only command can be retried. After a print or settings write, check the printer before trying again.

### Status, battery, and configuration

```sh
nelko-p21 status --yes --plain
nelko-p21 battery --yes --json
nelko-p21 config --yes --json
nelko-p21 config --timeout 15 --beep off --dry-run --json
nelko-p21 config --timeout 15 --beep off --yes --json
```

These are example `result` objects from the success envelope. Placeholders stand in for raw hex.

```json
{
  "device": {"id": "<opaque ID>", "name": "P21"},
  "mtu": 666,
  "ready": true,
  "readiness_hex": "00",
  "readiness_truncated": false,
  "battery": {"reply_hex": "<hex>", "reply_bytes": 12, "reply_truncated": false, "value": 117, "second_byte": 0, "units": "undecoded"},
  "status": {"name": "READY", "raw": 0},
  "roll": {
    "paper_code": "<hex>",
    "tag_format": 1, "trade_flag": 2, "color": "white", "batch": 3, "style": "gapped",
    "label_width_mm": 14, "label_length_mm": 40, "usable_label_width": 15, "gap_mm": null,
    "roll_outer_size": 18, "roll_total_length": 21, "tag_readable": true, "crc_ok": true
  }
}
```

`status` uses `"unknown"` for unrecognized status bytes and still returns the raw integer. An unreadable tag has `paper_code: null` and `tag_readable: false`. `gap_mm` is null when the tag does not encode it, and the roll outer size, total length, and usable width are raw values. On Linux the `mtu` field is a fixed write size, not a negotiated value.

```json
{"percent": 99, "charging": true, "percent_reliable": false}
```

Use `battery` for decoded charge. The printer reports 99 percent while charging, so that value is not meaningful until charging stops.

```json
{"dpi": 203, "hardware_version": "0.0.3", "firmware_version": "4.2.4", "auto_off_minutes": 15, "auto_off_code": 1, "beep": false}
```

A config dry run shows `commands_hex` in send order, including the final `CONFIG?` read, and skips Bluetooth. A live update returns the read-back configuration after confirming the requested settings. If verification fails after a write was attempted, read `config --yes` before trying again. `error.details.settings_may_have_changed` is true and `job_may_have_printed` is false.

### Label input

`preview`, `encode`, and `print` take exactly one input:

- `--text LINE`, repeated 1 to 8 times. Lines are centered and sized to fit the label. The font differs by platform.
- `--png FILE`, a static PNG up to 1 MiB and 284 × 96 pixels. It is thresholded to black and white and centered, never resized.

`print-batch --file FILE` reads NDJSON with one object per line, such as `{"text":["First line","Second line"]}` or `{"png":"label.png"}`. The default limit is 50 jobs, and `--max-count` accepts 1 through 500. The whole batch is validated and encoded before Bluetooth opens. Details are in the [CLI contract](docs/cli-contract.md).

Exact input pixels produce the same job bytes on both platforms. Text can fit or look different, so use a PNG when identical output matters.

## Exit codes

| Exit | Meaning and error codes |
| --- | --- |
| 0 | Success |
| 2 | Invalid invocation or input<br>`invalid_request` `png_invalid` |
| 3 | Unsupported platform or device<br>`unsupported_target` |
| 4 | Confirmation or policy refusal<br>`confirmation_required` |
| 5 | Local rendering, encoding, or output failure<br>`output_conflict` `render_failed` `encode_failed` |
| 6 | Transport, session, or query protocol failure before any current job write<br>`device_not_found` `device_ambiguous` `transport_busy` `transport_open_failed` `transport_write_failed` `reply_timeout` `reply_malformed` `reply_wrong_prefix` `reply_wrong_length` `reply_crc_mismatch` `reply_invalid_bcd` `config_verification_failed` |
| 7 | Readiness gate failed before the current job write<br>`not_ready` `readiness_timeout` |
| 8 | Acknowledgement failure or an uncertain job write<br>`ack_timeout` `ack_invalid` `transport_write_failed` |
| 9 | Internal error<br>`internal` |

Exit 1 is reserved. A `transport_write_failed` exits 6 when it happens before the job write and 8 when it happens during it. In a batch, `error.details` reports `stopped_at`, `completed_count`, and `completed_jobs` so you can avoid repeating earlier labels.

## Architecture

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/architecture-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/architecture-light.svg">
    <img alt="Architecture: an agent or shell calls the shared nelko-p21 contract. A Swift core uses IOBluetooth RFCOMM on macOS 13 or later and has been verified on hardware. A Rust core uses an AF_BLUETOOTH RFCOMM socket on channel 1 or a serial tty on Linux. One Linux print worked via /dev/rfcomm0. The direct socket still needs a hardware retest. Both cores read the same fixtures." src="docs/assets/architecture-light.svg" width="100%">
  </picture>
</p>

*Flow: agent or shell, the shared contract, one of two cores, its transport, then the printer. Both cores read the same fixtures.*

The macOS build is the Swift package: `NelkoP21Core` holds the protocol, the `Transport` and `Session` seam, and rendering with CoreText and ImageIO, and `NelkoP21Bluetooth` adds IOBluetooth RFCOMM. The Linux build is the Rust crate in `linux/`, with its own raster encoder and a kernel RFCOMM socket or tty transport.

The [contract fixtures](contract/README.md) cover the schema, command bytes, reply decoding, error envelopes, and job encoding. `swift test` and `cargo test` both read them, and CI runs a macOS job and a Linux job.

On Linux, `doctor --json` keeps the existing result keys: `macos_version` is `"not applicable"`, `bluetooth_framework_available` reports whether a kernel Bluetooth adapter is present, and `paired_p21_count` counts the unique known or connected P21 candidates shown by `devices`. With no adapter and no explicit tty path, a live command returns `unsupported_target`.

## Limitations

The full list, with what was verified on hardware and what was not, lives in [docs/LIMITATIONS.md](docs/LIMITATIONS.md). The short version:

- **Linux hardware coverage is limited.** A v0.0.3 build printed one label through `/dev/rfcomm0` on a Proxmox host with Intel Bluetooth (`printer_acknowledged: true`, 16 acknowledgement bytes). Discovery and printing through the direct RFCOMM socket still need a hardware retest.
- **Text can differ across platforms.** Rust text rendering uses a built-in ASCII bitmap font, so it can fit or look different from macOS. Use a PNG for matching output.
- **Acknowledgement is not paper output.** The reply fields are undecoded. The CLI records software-observable results only.
- **Limited live evidence.** Only `READY`, `NO_PAPER`, and the stock-roll label block have been observed on this printer. Battery, config, settings, and the other status values were decoded from observed behavior and public protocol notes, not yet verified on live hardware.
- **One label size.** Only 14 × 40 mm is supported. Other sizes, densities, and directions are unproven.
- **One printer at a time.** Several paired P21s are tested with fakes, not live.
- **Unsigned macOS binary.** There is no signature or notarization, and first-run Bluetooth permission behavior is unverified in CI.
- **No Windows support.**
- **Full live acceptance is pending.** See the [checklist](docs/live-acceptance.md).

## Privacy

Bluetooth addresses are accepted only as selectors. Output identifies printers by name and an opaque ID, and address-shaped strings are redacted. The [privacy guard](scripts/check-no-hardware-address.sh) checks every tracked file in CI without echoing a match.

## Docs

- [CLI contract](docs/cli-contract.md): flags, limits, JSON envelope, exit codes
- [Contract fixtures](contract/README.md): the shared tests behind both builds
- [Protocol notes](docs/protocol.md): discovery, readiness, job framing, acknowledgement
- [Live acceptance checklist](docs/live-acceptance.md)
- [Live transport investigation](docs/live-transport-investigation.md)
- [Layout calibration](docs/p21-layout-calibration-2026-09-14.md)
- [Wayfinder map](https://github.com/KalebCole/nelko-p21-cli/issues/15)

## License

[MIT](LICENSE)
