# P21 protocol and evidence

## Discovery and lifecycle (#17)

The CLI reads the macOS IOBluetooth paired device list. The case-insensitive name rule is a scope filter, not model attestation. Paired, nearby, powered on, ACL-connected, RFCOMM-open, and responsive are distinct states. The CLI does not scan for nearby unpaired devices or actively disconnect an ACL link. Pair once in macOS Bluetooth settings if needed.

Before opening, the core polls the transport for a temporary block. The macOS adapter treats an active ACL link, detected through `IOBluetoothDevice.isConnected()`, as a block. The adapter opens native RFCOMM channel 1 with `openRFCOMMChannelSync:withChannelID:delegate:` and requires success, an open non-null channel, and a positive MTU. It maps native result `0xe00002bc` to a transport busy error. The core may retry that error up to three total open attempts within the configured ACL wait window; no command or job bytes have been sent at that point. All other open failures stop the invocation. After an operation the adapter closes the RFCOMM channel. The next invocation can observe an ACL link that is still up, in which case it waits again. The native synchronous open and write calls retain their own OS timing.

Writes use `writeSync:length:` with at most the current MTU per chunk. The delegate receives asynchronous bytes; the adapter drives its run loop while collecting them. A read waits until the monotonic deadline for initial bytes and allows approximately 0.3 seconds for trailing bytes after the first observed bytes. It retains at most 256 response bytes and marks an over-limit response as truncated.

## Readiness, jobs, and acknowledgement (#18, #19)

Readiness is the command `ESC ! ? CR LF` (hex `1b 21 3f 0d 0a`). The gate passes only for exactly one byte `00`. The initial probe of a print or batch refuses an unexpected reply (`not_ready`) or silence (`readiness_timeout`). On subsequent batch jobs, silence and single-byte nonzero responses may be polled within the configured readiness budget; they are not decoded as any particular printer state. A multi-byte or truncated readiness reply stops immediately. Each job requires a passing readiness gate in the same session before sending any of its bytes.

Send one copy with these exact bytes, using CRLF as the line ending:

```text
ESC ! o CRLF
SIZE 14.0 mm,40.0 mm CRLF
GAP 5.0 mm,0 mm CRLF
DIRECTION 1,1 CRLF
DENSITY 15 CRLF
CLS CRLF
BITMAP 0,0,12,284,1,<3408 raw raster bytes> CRLF
PRINT 1 CRLF
```

The first five bytes are `1b 21 6f 0d 0a`. The full framed job is 3,515 bytes. Report `acknowledged` only after all writes succeed and a non-truncated, 16-byte reply arrives within the response window. The captured reply was `000c011203000301121215280f0eed03`. Compare length, not payload: its fields are undecoded. Zero reply bytes cause `ack_timeout`; any other length than 16 or an over-limit response causes `ack_invalid`. Partial transmission is possible when a native write fails and the API does not report how much reached the device. Never automatically resend after any job write attempt, including the first chunk.

## Status, battery, and configuration

`status` sends raw `ESC ! ?` (`1b 21 3f`), then raw `ESC ! o` (`1b 21 6f`), then `BATTERY?\r\n` for the legacy battery fields. It waits for each reply before writing the next command. The raw queries omit CRLF and expect exactly one and 16 response bytes, respectively. Printing still uses the readiness and job framing above.

The status byte decodes to `READY` (00), `LID_OPEN` (01), `FEEDING` (02), `PAPER_ERROR` (03), `NO_PAPER` (04), `PAUSED` (10), `BUSY` (20), `OUT_OF_PAPER` (24), `LOW_BATTERY` (30), `OVERHEATED` (80), or `NO_POWER` (90), with codes in hex. Unknown codes retain the raw byte.

The roll reply begins with a status byte and a tag length of 12. The next 12 bytes are the paper code and contain the tag format, trade flag, color, batch, style, size, length, and label dimensions. Format 2 and later tags use the low nibble for style and may provide a nonzero gap in mm. All-zero tag data has no readable paper code. The last two bytes are a big-endian CRC16/MODBUS over the first 14 bytes (initial value `0xffff`, polynomial `0xa001`).

`battery` expects ASCII `BATTERY `, a byte with two BCD digits, a charging flag, and CRLF. `status` retains the raw hex, byte count, truncation flag, and unsigned payload bytes for compatibility. The 2026-09-14 raw reply had payload `75 00` in hex. The decoded percentage does not gate printing.

`config` expects ASCII `CONFIG `, at least 10 payload bytes, and CRLF. The first 10 bytes hold a big-endian DPI, three hardware version bytes, three firmware version bytes, then one auto-off code and one beep flag. Extra bytes are ignored. Text prefixes are matched case-insensitively at the start, and only the final CRLF ends the reply because the binary payload can include CRLF. Settings use ASCII `TIMER ` or `BEEP ` followed by a raw value byte and CRLF. Neither setting sends a reply; a subsequent `CONFIG?` confirms the new values.

## Raster and PNG input (#20)

Prepare a 284 × 96 landscape canvas, then rotate it clockwise into a 96 × 284 raster. A landscape coordinate `(x,y)` measured from the top left maps to raster `(95-y,x)`. Pack twelve bytes per row, MSB first, zero for black and one for white; a blank label contains 3,408 bytes of `ff`. The [CLI contract](cli-contract.md) defines accepted PNGs and normalization. Print dry runs follow the exact render and encode path, skip transport, and return a job SHA-256 and length.

The golden test checks that the 96 × 284 reference PNG from the 2026-12-13 live run produces the captured 3,515-byte job byte for byte. PNG SHA-256: `c1d8352aa282bb9d3633efd84c9b20d0a7dcc9aa83add335b3e78429f8b6f3ed`. Job SHA-256: `1b0487494a91e66592e96e38fe08b506b3ae2dda77089941bab9af4516d5cccc`.

## Verified vs. unverified

| Subject | Verified evidence | Unverified or undecoded |
| --- | --- | --- |
| Native RFCOMM and ACL wait | Channel 1 and MTU 666 observed; immediate reopen returned `0xe00002bc` and later succeeded after ACL disconnect, 2026-09-14. Native label submission repeated 2026-12-13. | Candidate's discovery and permission behavior, multiple paired devices, and automated reconnect after a power cycle. |
| Readiness and one-session pacing | `00` readiness, clockwise 14 × 40 mm jobs, and acknowledgement pacing in a [14-label run](https://github.com/KalebCole/nelko-p21-cli/issues/4#issuecomment-5672455769) on 2026-09-14 and a six-label run on 2026-12-13. | Other conditions are not used to gate printing beyond failing the readiness check. |
| Terminal acknowledgement | Fully successful writes followed by a 16-byte response, observed on both dates. | Field meanings, negative acknowledgement shapes, and whether any reply proves paper output. |
| Status and roll | Only `READY`, `NO_PAPER`, and the stock-roll label block have been observed on this printer. | Other status values and tag formats are unverified. |
| Battery, config, and settings | A raw battery response was captured on 2026-09-14. | The new fields and settings were decoded from observed behavior and public protocol notes, not yet verified on live hardware. |
| Candidate PNG path | Golden raster job equality, rotation, alpha, threshold, size limits, and dry run verified offline. | Independent PNG through this CLI to live hardware. |

See the historical [transport investigation](live-transport-investigation.md) and [layout calibration](p21-layout-calibration-2026-09-14.md). The prototype evidence informed the candidate; building and testing it did not open Bluetooth or submit a label.
