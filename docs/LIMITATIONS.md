# Limitations

## Platform support

v0.0.4 supports macOS 13 or later with Swift and Linux with Rust. Windows is unsupported. macOS uses native IOBluetooth. On Linux, direct RFCOMM needs a printer known to BlueZ, a Bluetooth adapter with kernel RFCOMM support, and permission to open the socket. Discovery combines `bluetoothctl devices` and `bluetoothctl devices Connected`. An unbonded printer can disappear from BlueZ after disconnecting; rediscover it in system Bluetooth settings if needed. To use a tty, bind channel 1 with `rfcomm bind` and pass `--device /dev/rfcomm0` with `--yes`. Binding may require administrator privileges; opening the tty requires read and write access. See the [Linux quick start](../README.md#linux) for build and binding instructions.

`doctor` checks for a kernel adapter on Linux and counts the same candidates as `devices` in `paired_p21_count`. It does not test whether the adapter is powered or prove that a connection will work. No adapter or no discovery utility can mean an empty `devices` result. The Linux stream uses a conservative fixed write size; the `mtu` field reports this size rather than a negotiated value.

Swift uses CoreText for text, while Linux uses a built-in ASCII bitmap font. Linux displays a replacement glyph for unsupported characters. The same text may fit or look different depending on the platform. For matching job bytes, use a static PNG with exact black and white pixels. Linux thresholds PNG sample values after compositing onto white; Swift also applies system color management. Color profiles and borderline colors may therefore affect the bitmap differently. The shared fixtures check exact monochrome pixels and an RGBA PNG with transparency and threshold cases.

## Verified on hardware

- Native macOS IOBluetooth RFCOMM channel 1 opened successfully. MTU 666 was observed.
- `READY` (`0x00`) and `NO_PAPER` (`0x04`) are the only status values observed on this printer. The stock-roll label block has been observed. The printer also replied with 16 bytes after the full job.
- The 3,515-byte, single-copy job for 14 × 40 mm labels used `DENSITY 15`, `DIRECTION 1,1`, and clockwise rotation from the landscape canvas. The rotation was accepted pixel for pixel.
- A [14-label run](https://github.com/KalebCole/nelko-p21-cli/issues/4#issuecomment-5672455769) on 2026-09-14 and a six-label run on 2026-12-13 produced clean labels. This CLI candidate was built and tested offline.
- A Linux v0.0.3 build printed one label through `/dev/rfcomm0` on a Proxmox host with Intel Bluetooth. The command used `--ack-timeout 20 --acl-timeout 20` and returned `printer_acknowledged: true` with 16 acknowledgement bytes.

## Unexplored, unverified, or out of scope

- The acknowledgement fields are undecoded. A 16-byte reply after a complete write does not prove paper output, label presence, or job completion on paper. The CLI records software-observable results only.
- Battery percentage and charging, configuration, settings, and the remaining status values were decoded from observed behavior and public protocol notes, not yet verified on live hardware. A raw `BATTERY?` response was captured on 2026-09-14; its decoded values were not confirmed. The printer is reported to return 99 percent while charging, so `percent_reliable` is false in that state. No battery threshold is enforced.
- The stock roll has a 5 mm gap. The stock tag does not encode a decoded gap; `gap_mm` is null unless a format 2 or later tag provides a nonzero value. The units of the roll outer size, roll total length, and usable width are unknown.
- Sizes other than 14 × 40 mm are unsupported and unproven. Density other than 15 and `DIRECTION` other than `1,1` are unproven.
- The CLI supports one P21 at a time. Behavior with multiple paired P21s is tested with fakes and untested live.
- The binary has no distribution signature or Apple notarization. First-run macOS Bluetooth permission (TCC) behavior for the CLI is unverified in CI. A one-time Bluetooth permission prompt or pairing step in macOS may be required.
- Reconnect after a power cycle has no proven automation beyond the ACL wait and bounded retry for `0xe00002bc`.
- `config` can set auto-off and beep, then verify the requested values by reading them back. Persistence across a power cycle is unverified. There are no firmware or reset commands.
- Linux discovery and printing through the direct RFCOMM socket without `rfcomm bind` still need a hardware retest. Automated tests cover discovery with simulated BlueZ listings and the tty exchange with a pseudo-terminal. See the [live acceptance checklist](live-acceptance.md).
