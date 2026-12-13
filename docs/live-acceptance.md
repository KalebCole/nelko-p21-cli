# Live acceptance checklist

Run this later on a Mac with one powered-on, paired P21, 14 × 40 mm stock, and permission to produce four labels. This checklist has not been run against the CLI candidate. Use a disposable directory. Record the candidate commit, macOS version, exit codes, and sanitized JSON. Do not collect Bluetooth addresses or share Bluetooth system logs. Stop on any nonzero exit; if `job_may_have_printed` is true, look at the printer before taking further action. Do not automatically replay the command or entire batch.

1. Run `nelko-p21 doctor --json` and `nelko-p21 devices --json`. Expect `ok: true`, `bluetooth_framework_available: true`, and one candidate with `name` and `id`. Pair in macOS settings if necessary. Record any one-time pairing or Bluetooth permission prompt. If testing discovery with extra paired candidates, select the intended P21 with `--device` and its opaque ID for the remaining commands.
2. Run `nelko-p21 status --yes --json`. Expect the success envelope with `operation: "p21.status"`, `dry_run: false`, and `result` containing `device`, positive `mtu` (historically 666), `ready: true`, `readiness_hex: "00"`, and `battery`. Record the raw battery reply, `reply_bytes`, and warnings; `units` should be `"undecoded"` even when parsed. Investigate before proceeding if readiness is false. Record any ACL delay or busy error after status closes.
3. Independently create a static PNG named `label.png` no larger than 284 × 96, with an obvious black top-left mark and readable text. Run `nelko-p21 preview --png label.png --out review.png --json` to inspect the normalized canvas. Run `nelko-p21 print --png label.png --dry-run --json`, then `nelko-p21 print --png label.png --yes --json` once. The plan should report `dry_run: true`, `state: "planned"`, `job_bytes: 3515`, and a SHA-256. The actual result should have the same size and hash, `dry_run: false`, `state: "acknowledged"`, `printer_acknowledged: true`, `ack_bytes: 16`, and a 32-character `ack_hex`. Separately record whether the mark orientation, legibility, and output match the preview.
4. Save the following three lines as `batch.ndjson`. Run `nelko-p21 print-batch --file batch.ndjson --dry-run --json` and then `nelko-p21 print-batch --file batch.ndjson --yes --json` once.

   ```ndjson
   {"text":["Acceptance","1 of 3"]}
   {"text":["Acceptance","2 of 3"]}
   {"text":["Acceptance","3 of 3"]}
   ```

   Expect `operation: "p21.print-batch"`, `ok: true`, `dry_run: false`, and `result.completed_count: 3`. Expect three entries under `result.jobs`, in index order, each with a matching dry-run hash and 3,515-byte size, `state: "acknowledged"`, `printer_acknowledged: true`, and a 16-byte acknowledgement. Record elapsed time, the count and order of labels you observe, and any unexpected output. On failure capture `error.code`, `error.details.stopped_at`, `completed_count`, and `job_may_have_printed`; earlier acknowledgements do not justify replaying those entries.

Keep physical observations in the acceptance report. They are not represented as a CLI success state.
