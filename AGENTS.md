# Agent Instructions for `nelko-p21-cli`

## Scope and repository layout

- This repository has:
  - Swift package for macOS: `Sources/NelkoP21Core`, `Sources/NelkoP21Bluetooth`, `Sources/NelkoP21CLI`, `Tests/NelkoP21CoreTests`
  - Rust crate for Linux: `linux/`
  - Shared contract fixtures: `contract/`
  - Documentation and scripts: `docs/`, `scripts/`

## Build and test commands (must match CI)

- Run commands exactly as in `.github/workflows/ci.yml`.

- macOS job (run from repository root):
  - `swift build -c release`
  - `swift test`
  - `scripts/check-no-hardware-address.sh`

- Linux job:
  - In `linux/`:
    - `cargo build --release --locked`
    - `cargo test --locked`
    - `rustup target add x86_64-unknown-linux-musl`
    - `CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld cargo build --release --locked --target x86_64-unknown-linux-musl`
    - `binary=target/x86_64-unknown-linux-musl/release/nelko-p21`
    - `file "$binary"`
    - `readelf -lW "$binary" > "$RUNNER_TEMP/nelko-p21-segments.txt"`
    - `readelf -dW "$binary" > "$RUNNER_TEMP/nelko-p21-dynamic.txt"`
    - `if grep -q INTERP "$RUNNER_TEMP/nelko-p21-segments.txt" || grep -q NEEDED "$RUNNER_TEMP/nelko-p21-dynamic.txt"; then exit 1; fi`
    - `"$binary" doctor --json`
  - Back at repository root:
    - `scripts/check-no-hardware-address.sh`

## Contract alignment rule

- `swift test` and `cargo test --locked` both read `contract/fixtures`.
- Any CLI behavior change must keep Swift, Rust, and contract fixtures aligned.

## Privacy rules

- Never print, log, or commit a Bluetooth MAC address.
- Never print, log, or commit a CoreBluetooth peripheral UUID.
- Apply this rule to code, tests, fixtures, docs, commit messages, and PR text.
- Run `scripts/check-no-hardware-address.sh` before opening a PR.

## Public repository content rule

- Do not mention third-party projects, libraries, people, or organizations as sources or credits anywhere in repository content.

## Hardware safety

- Do not run commands that connect to or print on hardware.
- Do not run commands that require `--yes`.
- For hardware checks, use offline commands only: never connect to or print on the printer.
- Toolchain setup and build dependency downloads may use the network, including `rustup target add x86_64-unknown-linux-musl`.

## Workflow expectations

- Work on a focused branch.
- Open a PR against `main`.
- Ensure CI passes.
- Do not merge from agent workflows.

