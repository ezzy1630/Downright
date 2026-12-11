#!/usr/bin/env python3
"""Reject source patterns that have shipped the same bug more than once.

Each rule names the code to use instead. A waiver is a comment on the same
line or up to four lines above, saying why the pattern is right there.
"""
from pathlib import Path
import re
import sys

RULES = [
    {
        # b95441c, 91d7017, 220aa88, caa890f, 17a7e15: an unreadable settings,
        # recents or history file read as "missing", then overwritten.
        "name": "read-failure-as-missing",
        "pattern": re.compile(
            r"try\?.*\b(?:Data|String|NSString|NSDictionary)\(contentsOf"
            r"|try\?\s*DocumentIO\.read\w*\("
            r"|\.contents\(atPath:"),
        "waiver": "unreadable-ok:",
        "message": ("this treats a file that can't be read as if it were missing, and the next "
                    "save overwrites it. Use SavedFile.read(url) { ... } "
                    "(Sources/DownrightApp/Support/SavedFile.swift) and handle .unreadable. If "
                    "Downright never writes this file, say what happens instead in a comment: "
                    "// unreadable-ok: <reason>"),
    },
]


def findings(text):
    """Yield (line number, rule) for each violation in one Swift file."""
    lines = text.splitlines()
    for number, line in enumerate(lines, 1):
        if line.lstrip().startswith("//"):
            continue
        for rule in RULES:
            if not rule["pattern"].search(line):
                continue
            nearby = lines[max(0, number - 5):number]
            waived = any(re.search(re.escape(rule["waiver"]) + r"\s*\S", entry) for entry in nearby)
            if not waived:
                yield number, rule


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
    failed = False
    for path in sorted((root / "Sources").rglob("*.swift")):
        for number, rule in findings(path.read_text(encoding="utf-8")):
            failed = True
            print(f"{path.relative_to(root)}:{number}: [{rule['name']}] {rule['message']}", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
