# Shared contract fixtures

Both cores read these fixtures. Swift generates its schema independently; Linux uses the checked-in schema for help, flags, and error metadata. Changes to the public contract must update the schema fixture and the behavior exercised by both suites.

- `commands.json`: exact query and settings bytes, in hex.
- `replies.json`: raw reply hex and expected decoded fields or full error objects.
- `cli.json`: expected JSON envelopes and process exit codes. Cases with `replies` use a local fake printer. `linux_json` records outputs that differ on Linux.
- `label.bits`: the 284 by 96 landscape bitmap, row major, one bit per pixel, MSB first. Zero is ink. Packing is continuous across row boundaries.
- `label.png`: a 5 by 3 RGBA input with exact pixels, including threshold and alpha cases. Centering and thresholding produce `label.bits`.
- `label.p21`: the exact job expected from either bitmap input after clockwise rotation.
