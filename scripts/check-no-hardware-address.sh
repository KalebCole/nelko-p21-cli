#!/bin/sh
set -eu
exec python3 -c '
import os
import re
import subprocess
import sys
from pathlib import Path

pattern = re.compile(rb"[0-9a-f]{2}(?:[:-][0-9a-f]{2}){5}|(?<![0-9a-f])[0-9a-f]{12}(?![0-9a-f])", re.I)

def safe_name(name):
    redacted = pattern.sub(b"[redacted]", os.fsencode(name))
    return os.fsdecode(redacted).encode("unicode_escape").decode("ascii")

def check(name, data):
    matches = list(pattern.finditer(data))
    for line in sorted({data.count(b"\n", 0, m.start()) + 1 for m in matches}):
        print(f"{safe_name(name)}:{line}: possible hardware address", file=sys.stderr)
    return bool(matches)

if sys.argv[1:] == ["--stdin"]:
    sys.exit(check("<stdin>", sys.stdin.buffer.read()))
if sys.argv[1:]:
    sys.exit("usage: check-no-hardware-address.sh [--stdin]")

root = subprocess.check_output(["git", "rev-parse", "--show-toplevel"]).rstrip(b"\n")
paths = subprocess.check_output(["git", "ls-files", "-z", "--cached"], cwd=root).split(b"\0")
# Also catch local Linux sources and shared fixtures before they are staged.
paths += subprocess.check_output(
    ["git", "ls-files", "-z", "--others", "--exclude-standard", "--", "linux/", "contract/fixtures/"],
    cwd=root,
).split(b"\0")
failed = False
for path in dict.fromkeys(filter(None, paths)):
    p = Path(os.fsdecode(os.path.join(root, path)))
    failed |= check("<tracked path>", path)
    try:
        data = os.fsencode(os.readlink(p)) if p.is_symlink() else p.read_bytes()
    except OSError:
        print(f"{safe_name(path)}:1: cannot scan tracked file", file=sys.stderr)
        failed = True
        continue
    failed |= check(path, data)
sys.exit(failed)
' "$@"
