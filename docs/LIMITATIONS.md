# Limitations

## Platform support

v0.0.2 supports macOS 13 or later only. Bluetooth access goes through the `Transport` and `Session` protocols in `NelkoP21Core`. The only backend is the macOS IOBluetooth adapter in `NelkoP21Bluetooth`, which handles the native connection checks, RFCOMM channel selection, and error mapping. Linux and Windows backends are not implemented and would plug in behind the same protocols.

Rendering in `NelkoP21Core/Raster.swift` uses CoreGraphics, CoreText, and ImageIO for drawing, text, and PNG handling. Adding a Bluetooth backend alone would leave this separate portability gap. A port also needs to replace or adapt the Darwin file I/O and CLI entry point.

## Verified live in prototype runs

- Native macOS IOBluetooth RFCOMM channel 1 opened successfully. MTU 666 was observed.
- `READY` (`0x00`) and `NO_PAPER` (`0x04`) are the only status values observed on this printer. The stock-roll label block has been observed. The printer also replied with 16 bytes after the full job.
- The 3,515-byte, single-copy job for 14 × 40 mm labels used `DENSITY 15`, `DIRECTION 1,1`, and clockwise rotation from the landscape canvas. The rotation was accepted pixel for pixel.
- A [14-label run](https://github.com/KalebCole/nelko-p21-cli/issues/4#issuecomment-5672455769) on 2026-09-14 and a six-label run on 2026-12-13 produced clean labels. This CLI candidate was built and tested offline.

## Unexplored, unverified, or out of scope

- The acknowledgement fields are undecoded. A 16-byte reply after a complete write does not prove paper output, label presence, or job completion on paper. The CLI records software-observable results only.
- Battery percentage and charging, configuration, settings, and the remaining status values were decoded from observed behavior and public protocol notes, not yet verified on live hardware. A raw `BATTERY?` response was captured on 2026-09-14; its decoded values were not confirmed. The printer is reported to return 99 percent while charging, so `percent_reliable` is false in that state. No battery threshold is enforced.
- The stock roll has a 5 mm gap. The stock tag does not encode a decoded gap; `gap_mm` is null unless a format 2 or later tag provides a nonzero value. The units of the roll outer size, roll total length, and usable width are unknown.
- Sizes other than 14 × 40 mm are unsupported and unproven. Density other than 15 and `DIRECTION` other than `1,1` are unproven.
- The CLI supports one P21 at a time. Behavior with multiple paired P21s is tested with fakes and untested live.
- The binary has no distribution signature or Apple notarization. First-run macOS Bluetooth permission (TCC) behavior for the CLI is unverified in CI. A one-time Bluetooth permission prompt or pairing step in macOS may be required.
- Reconnect after a power cycle has no proven automation beyond the ACL wait and bounded retry for `0xe00002bc`.
- `config` can set auto-off and beep, then verify the requested values by reading them back. Persistence across a power cycle is unverified. There are no firmware or reset commands.
- This candidate's end-to-end live behavior, including the independently generated PNG input path, awaits the [live acceptance checklist](live-acceptance.md).
