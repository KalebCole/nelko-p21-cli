# CLI contract, v0.0.4

`nelko-p21 COMMAND [options]` accepts global options before or after the command. Give each option value as a separate argument. `nelko-p21 COMMAND --help` and `nelko-p21 help COMMAND` describe the options. Use `nelko-p21 schema --json --results-only` for machine-readable command, flag, limit, error, and exit metadata.

| Global option | Behavior |
| --- | --- |
| `-j`, `--json` | One JSON document on stdout, including on failure. Default when stdout is not a terminal. |
| `-p`, `--plain` | TSV on stdout without color. Mutually exclusive with `--json`. |
| `-n`, `--dry-run` | Describe the operation without opening Bluetooth or writing files. On print and batch, read input and prepare exactly the bytes a real submission would use. Local validation can still fail. |
| `--results-only` | With JSON, return the result object on success. Failure envelopes are unchanged. |
| `--no-input` | Never prompt. This is also the default; RFCOMM requires explicit `--yes`. |
| `--color auto\|always\|never` | ANSI color in human mode only. `auto` uses each stream's terminal status. |
| `-h`, `--help` | Show help in the selected output mode. |

Human output is the default in a terminal. It writes results to stdout and errors and warnings to stderr. TSV uses sorted `key<TAB>value` rows, one per top-level result field, with dotted keys for each field of the new `status` and `roll` objects. String values escape backslash, tab, carriage return, and newline. Arrays and other objects use compact JSON with sorted keys; numbers, booleans, and null use JSON spelling. Plain errors are an `error<TAB>JSON` row on stderr and warnings are `warning<TAB>message` rows.

## Commands and inputs

| Command | Options and behavior |
| --- | --- |
| `version`, `--version` | `version` contains the CLI version. The alias accepts the same output flags. |
| `schema` | Describes the CLI. Select JSON for the complete catalog. |
| `devices` | Lists names and opaque IDs for paired P21 candidates on macOS, or numbered `/dev/rfcomm*` nodes on Linux. Linux entries also have `path` and `usable`. No connection. |
| `doctor` | Reports Bluetooth availability and `paired_p21_count`. Linux reports usable tty count in that field and lists all entries under `rfcomm_devices`. On Linux, `macos_version` is `"not applicable"`, and `bluetooth_framework_available` means a kernel adapter is present. No connection. |
| `status` | `--yes`, optional `--device`, `--ack-timeout`, and `--acl-timeout`. Adds decoded `status` and `roll` to device, MTU, readiness, and legacy raw battery fields. An absent or unrecognized legacy battery reply is a warning. An absent or malformed status or roll reply is an error. |
| `battery` | `--yes`, optional `--device`, `--ack-timeout`, and `--acl-timeout`. Returns `percent`, `charging`, and `percent_reliable`. The percent is unreliable while charging. |
| `config` | `--yes`, optional `--device`, `--ack-timeout`, and `--acl-timeout`. Reads DPI, hardware and firmware versions, the auto-off code and minutes, and the beep state. Optional `--timeout 0\|15\|30\|60` or `--beep on\|off` writes settings and confirms them by reading back. |
| `preview` | `--text LINE` or `--png FILE`, plus `--out FILE`. Writes the monochrome landscape PNG and reports dimensions and PNG byte count. |
| `encode` | Same input and output flags as preview. Writes the 3,515-byte job and reports its byte count and SHA-256. |
| `print` | Same label input as preview, plus `--yes`, optional `--device`, `--acl-timeout`, and `--ack-timeout`. |
| `print-batch` | `--file FILE`, `--yes`, optional `--device`, `--acl-timeout`, `--ack-timeout`, `--ready-timeout`, and `--max-count`. |

Preview and encode require a new output path in a writable directory and do not overwrite existing files. Dry runs skip writing and do not prove that the output path is writable. Dry runs on Bluetooth commands skip both discovery and connection. Print dry runs report `state: "planned"`, `job_bytes`, and `sha256`. Batch dry runs also report `planned_count` and include those fields with a one-based `index` per job.

Config dry runs return `commands_hex` in send order: timer if requested, beep if requested, and a final read. Live settings failures after a write was attempted set `error.details.settings_may_have_changed: true`, `retryable: false`, and `job_may_have_printed: false`. A read-back mismatch includes the resulting configuration under `error.details.config`. Read `config --yes` to check the current settings before issuing another write.

There are two label inputs. Choose one:

- `--png FILE`: a static PNG, at most 1 MiB, from 1 to 284 pixels wide and 1 to 96 high. The CLI rejects malformed, animated, truncated, and over-limit inputs. It does not resize, crop, rotate via image metadata, or accept an already rotated 96 × 284 raster. On macOS, ImageIO decodes the image and CoreGraphics composites it over white in 8-bit sRGB. Linux composites the decoded image samples over white. Each pixel becomes black when `2126*R + 7152*G + 722*B < 1280000`; otherwise it becomes white. The original size is centered on a white 284 × 96 canvas, rounding the top and left offsets down. The completed canvas is rotated clockwise once for job encoding.
- `--text LINE`: repeat 1 to 8 times. Each line must be nonblank, at most 512 UTF-8 bytes, with no control characters or line separators. Both cores center lines with a six-pixel margin and reject text that cannot fit. macOS chooses the largest integer size from 90 to 8 whose CoreText glyph bounds fit, using bold Arial, bold Helvetica, or the bold system font. Linux uses a built-in ASCII bitmap font. Use a monochrome PNG for matching output across platforms.

Batch files are UTF-8 NDJSON, at most 1 MiB total and 16 KiB per line, with no blank lines. Use one object with one field per line: `{"text":["First line","Second line"]}` or `{"png":"label.png"}`. Relative PNG paths resolve beside the batch file. The default limit is 50 jobs; `--max-count` accepts 1 through 500. The CLI reads, validates, renders, and encodes the whole batch before connecting. It opens one session, checks readiness before each job, waits for each acknowledgement, and stops on the first failure.

## Device and time limits

On macOS, auto selection requires exactly one paired candidate whose name starts with `P21` or contains `Nelko`, case-insensitively. Use `--device` with an exact name, opaque ID, or address to select a candidate. It overrides `NELKO_P21_DEVICE`. Non-P21 targets are refused before opening. IDs are the first eight hex characters of SHA-256 over the lowercase, separator-free address. Address-shaped output strings are redacted, including unexpected raw response text when it matches the privacy pattern.

On Linux, `--device` and `NELKO_P21_DEVICE` take an absolute tty path. The flag takes precedence, followed by the environment variable, then `/dev/rfcomm0`. If neither override is set and `/dev/rfcomm0` is missing, live commands return a non-retryable `device_not_found` with instructions for binding the tty. Linux IDs are derived from the path. In `devices` and `doctor`, `usable` means the path is a character device with read and write access. No tty is opened to verify that flag.

Time options accept seconds from 0.05 to 60. `--acl-timeout` (default 5) sets the busy-open retry window. On macOS it also bounds waiting for ACL disconnect. Native synchronous opens on macOS and tty opens on Linux can take longer. `--ack-timeout` (default 3 on macOS, 10 on Linux) sets how long to wait for the first byte of each query reply or job acknowledgement. A required query reply with no bytes returns `reply_timeout`, which is retryable for read-only commands. Response collection allows another 0.3 seconds after the first observed bytes to include trailing fragments. `--ready-timeout` (default 15) bounds polling on subsequent jobs in a batch. Each readiness probe waits up to 0.75 seconds for initial bytes, with the same trailing grace, and eligible retries are spaced by 0.25 seconds after a probe. No readiness query is repeated after the current job starts.

## JSON and exit status

A successful submission result looks like this (hash and device identifiers are placeholders):

```json
{"ok":true,"operation":"p21.print","dry_run":false,"result":{"state":"acknowledged","printer_acknowledged":true,"ack_bytes":16,"ack_hex":"000c011203000301121215280f0eed03","sha256":"<job SHA-256>","job_bytes":3515,"device":{"name":"P21","id":"<opaque ID>"}},"warnings":[]}
```

A failure looks like this:

```json
{"ok":false,"operation":"p21.print","error":{"code":"ack_timeout","message":"No acknowledgement bytes arrived after the job write.","hint":"Inspect the printer for possible output before resubmitting.","retryable":false,"job_may_have_printed":true}}
```

Operations are `p21.<command>` or `p21.cli` if no command was identified. Every error includes `code`, `message`, `hint`, `retryable`, and `job_may_have_printed`. `retryable` indicates that a subsequent manual attempt may be reasonable after resolving a pre-job condition. A failed native job write is ambiguous even at the first chunk, since the API does not report partial delivery. `job_may_have_printed` is then true and `retryable` is false. Once a job write is attempted, the CLI never automatically retries it.

Real batch success reports `completed_count` and `jobs` with each acknowledgement and index. In batch failures after processing starts, `error.details` includes `stopped_at` (one-based request position), `completed_count`, `completed_jobs`, and `failed_job_may_have_printed`. The top-level error flag is true if the stopped job may have reached the printer **or** any earlier job was acknowledged; a pre-write failure on a later job still has its pre-write exit code. Use these fields to avoid repeating earlier jobs.

| Exit | Class | Error codes |
| --- | --- | --- |
| 0 | Success | |
| 2 | Invalid invocation or input | `invalid_request`, `png_invalid` |
| 3 | Unsupported device or unavailable Bluetooth transport | `unsupported_target` |
| 4 | Confirmation or policy refusal | `confirmation_required` |
| 5 | Local render, encode, or output failure | `output_conflict`, `render_failed`, `encode_failed` |
| 6 | Discovery, transport, session, or query protocol failure | `device_not_found`, `device_ambiguous`, `transport_busy`, `transport_open_failed`, `transport_write_failed` before the job write, `reply_timeout`, `reply_malformed`, `reply_wrong_prefix`, `reply_wrong_length`, `reply_crc_mismatch`, `reply_invalid_bcd`, `config_verification_failed` |
| 7 | Readiness gate failure before the current job write | `not_ready`, `readiness_timeout` |
| 8 | Acknowledgement failure or an uncertain job write | `ack_timeout`, `ack_invalid`, `transport_write_failed` during the job write |
| 9 | Internal error | `internal` |

Exit 1 is reserved. Use the Swift executable on macOS 13 or later and the Rust executable on Linux.
