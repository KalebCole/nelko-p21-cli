# nelko-p21-cli

`nelko-p21` prepares and submits 14 × 40 mm labels to one paired Nelko P21 on macOS. A successful submission means the printer returned an acknowledgement. It does not confirm paper output.

## Platform support

v0.0.1 supports macOS 13 or later only. Bluetooth access goes through the `Transport` and `Session` protocols in `NelkoP21Core`. The only backend is the macOS IOBluetooth adapter in `NelkoP21Bluetooth`. Linux and Windows backends are not implemented and would plug in behind the same protocols.

Rendering uses Apple's CoreGraphics, CoreText, and ImageIO. A port also needs a renderer that works without those frameworks.

## Build and install

Use macOS 13 or later and Swift 5.9 or later. From a checkout:

```sh
swift build -c release
./.build/release/nelko-p21 version
mkdir -p "$HOME/.local/bin"
install -m 755 .build/release/nelko-p21 "$HOME/.local/bin/nelko-p21"
```

Add `$HOME/.local/bin` to your `PATH` to run `nelko-p21` directly. The package has no third-party dependencies.

## Quick start

These commands do not connect to Bluetooth:

```sh
nelko-p21 print --text "Equipment" --text "Shelf 3" --dry-run --json
nelko-p21 preview --text "Shelf 3" --out shelf-preview.png
nelko-p21 encode --png shelf-preview.png --out shelf.p21 --json
```

Pair your P21 once in macOS Bluetooth settings before using it. Use `nelko-p21 devices` to find its name and opaque ID. `status`, `print`, and `print-batch` require `--yes` to connect. See the [live acceptance checklist](docs/live-acceptance.md) for a first hardware run.

## Commands

| Command | Result |
| --- | --- |
| `version` | CLI version |
| `schema` | Machine-readable command, flag, and error catalog |
| `devices` | Paired P21 candidates by name and opaque ID |
| `status` | RFCOMM readiness and raw battery response |
| `preview` | Local 284 × 96 monochrome PNG |
| `encode` | Local P21 job file, byte count, and SHA-256 |
| `print` | One job submission and its acknowledgement |
| `print-batch` | Acknowledgements for a bounded NDJSON batch, stopping at the first failure |
| `doctor` | Local macOS version, Bluetooth transport availability, and paired P21 count |

Run `nelko-p21 COMMAND --help` for options. Use `--json` for the stable envelope or `--plain` for TSV. JSON is the default when stdout is not a terminal. Exit 0 means success; exits 2 through 9 distinguish input, unsupported target, policy, local output, transport, readiness, uncertain job outcome, and internal errors. Check the [CLI contract](docs/cli-contract.md) before handling failures. The CLI never automatically resends a job.

Bluetooth addresses are accepted only as selectors. CLI output identifies printers by name and opaque ID. The [privacy guard](scripts/check-no-hardware-address.sh) checks tracked files without echoing any match.

See the [protocol notes](docs/protocol.md), [limitations](docs/LIMITATIONS.md), and [Wayfinder map](https://github.com/KalebCole/nelko-p21-cli/issues/15) for scope and evidence.
