#!/usr/bin/env python3
"""Adds an iOS release to source.json, the SideStore / AltStore source.

Usage:
  Scripts/update-source.py --version 2.1.3 --build 25 --date 2026-11-04T19:19:19Z --size 15032608 \
      --url https://github.com/msk-mdi/ToWatchDB/releases/download/iOS-2.1.3/ToWatchDB.ipa \
      [--notes-file docs/release-notes/iOS-2.1.3.md]

A version already in the source is replaced. The newest version (by date) is also copied into the app's
top-level fields, which older SideStore and AltStore builds still read. The notes are Markdown; SideStore
shows plain text, so headings, bold and link targets are removed, and so is GitHub's generated changelog.
"""

import argparse
import json
import pathlib
import re

SOURCE = pathlib.Path(__file__).resolve().parent.parent / "source.json"
BUNDLE_ID = "com.mehdi.towatchdb"


def plain_notes(markdown: str) -> str:
    lines = []
    for line in markdown.splitlines():
        if line.startswith("**Full Changelog**") or line.startswith("## What's Changed"):
            break
        if line.startswith("#"):
            continue
        line = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", line)
        lines.append(line.replace("**", ""))
    return "\n".join(lines).strip()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    parser.add_argument("--date", required=True, help="ISO 8601, e.g. 2026-11-04T19:19:19Z")
    parser.add_argument("--size", required=True, type=int)
    parser.add_argument("--url", required=True)
    parser.add_argument("--notes-file")
    parser.add_argument("--min-os", default="18.0")
    args = parser.parse_args()

    notes = ""
    if args.notes_file:
        notes = plain_notes(pathlib.Path(args.notes_file).read_text(encoding="utf-8"))

    source = json.loads(SOURCE.read_text(encoding="utf-8"))
    app = next(a for a in source["apps"] if a["bundleIdentifier"] == BUNDLE_ID)

    entry = {
        "version": args.version,
        "buildVersion": args.build,
        "date": args.date,
        "localizedDescription": notes or f"ToWatchDB {args.version}",
        "downloadURL": args.url,
        "size": args.size,
        "minOSVersion": args.min_os,
    }

    versions = [v for v in app.get("versions", []) if v["version"] != args.version]
    versions.append(entry)
    versions.sort(key=lambda v: v["date"], reverse=True)
    app["versions"] = versions

    latest = versions[0]
    app["version"] = latest["version"]
    app["versionDate"] = latest["date"]
    app["versionDescription"] = latest["localizedDescription"]
    app["downloadURL"] = latest["downloadURL"]
    app["size"] = latest["size"]

    SOURCE.write_text(json.dumps(source, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"source.json: {args.version} ({args.build}), latest is {latest['version']}")


if __name__ == "__main__":
    main()
