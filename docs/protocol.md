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

## Status

`status` sends the readiness query and then `BATTERY?\r\n`, and closes the channel. The 2026-09-14 reply was `424154544552592075000d0a`: ASCII `BATTERY `, two bytes (`75 00` in hex), then CRLF. Report raw hex, byte count, whether collection was truncated, and the two bytes as unsigned integers only for that framing. The units are undecoded; the reply is informational and does not gate any print.

## Raster and PNG input (#20)

Prepare a 284 × 96 landscape canvas, then rotate it clockwise into a 96 × 284 raster. A landscape coordinate `(x,y)` measured from the top left maps to raster `(95-y,x)`. Pack twelve bytes per row, MSB first, zero for black and one for white; a blank label contains 3,408 bytes of `ff`. The [CLI contract](cli-contract.md) defines accepted PNGs and normalization. Print dry runs follow the exact render and encode path, skip transport, and return a job SHA-256 and length.

The golden test checks that the 96 × 284 reference PNG from the 2026-12-13 live run produces the captured 3,515-byte job byte for byte. PNG SHA-256: `c1d8352aa282bb9d3633efd84c9b20d0a7dcc9aa83add335b3e78429f8b6f3ed`. Job SHA-256: `1b0487494a91e66592e96e38fe08b506b3ae2dda77089941bab9af4516d5cccc`.

## Verified vs. unverified

| Subject | Verified evidence | Unverified or undecoded |
| --- | --- | --- |
| Native RFCOMM and ACL wait | Channel 1 and MTU 666 observed; immediate reopen returned `0xe00002bc` and later succeeded after ACL disconnect, 2026-09-14. Native label submission repeated 2026-12-13. | Candidate's discovery and permission behavior, multiple paired devices, and automated reconnect after a power cycle. |
| Readiness and one-session pacing | `00` readiness, clockwise 14 × 40 mm jobs, and acknowledgement pacing in a [14-label run](https://github.com/KalebCole/nelko-p21-cli/issues/4#issuecomment-5672455769) on 2026-09-14 and a six-label run on 2026-12-13. | Other readiness values and fault conditions have no decoded meaning. |
| Terminal acknowledgement | Fully successful writes followed by a 16-byte response, observed on both dates. | Field meanings, negative acknowledgement shapes, and whether any reply proves paper output. |
| Battery query | Matching response captured 2026-09-14. | Reply units and more recent behavior. |
| Candidate PNG path | Golden raster job equality, rotation, alpha, threshold, size limits, and dry run verified offline. | Independent PNG through this CLI to live hardware. |

See the historical [transport investigation](live-transport-investigation.md) and [layout calibration](p21-layout-calibration-2026-09-14.md). The prototype evidence informed the candidate; building and testing it did not open Bluetooth or submit a label.
