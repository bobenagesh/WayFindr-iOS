#!/usr/bin/env python3
"""Updates AltStore Classic / SideStore apps.json on tag-driven v* releases."""

from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import plistlib


def main() -> int:
    parser = argparse.ArgumentParser(description="Update apps.json with new verified release metadata.")
    parser.add_argument("--apps-json", default=pathlib.Path("apps.json"), type=pathlib.Path)
    parser.add_argument("--info-plist", default=pathlib.Path("Resources/Info.plist"), type=pathlib.Path)
    parser.add_argument("--version", required=True, help="Release version without leading 'v' (e.g. 1.0.1)")
    parser.add_argument("--download-url", required=True, help="Verified GitHub Release .ipa URL")
    parser.add_argument("--size", required=True, type=int, help="Exact byte size of the unsigned .ipa")
    parser.add_argument("--sha256", required=True, help="Lowercase 64-char SHA-256 checksum of the .ipa")
    parser.add_argument("--notes", default="", help="Optional release notes summary")
    args = parser.parse_args()

    with args.apps_json.open("r", encoding="utf-8") as fh:
        source = json.load(fh)

    apps = source.get("apps", [])
    if not apps:
        raise ValueError("apps.json does not contain any app entries.")

    app = apps[0]
    release_date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    new_entry = {
        "version": args.version,
        "buildVersion": args.version,
        "date": release_date,
        "localizedDescription": args.notes.strip()
        or f"Marg (Saarathi) iOS {args.version} verified unsigned release (SHA-256: {args.sha256[:12]}...).",
        "downloadURL": args.download_url,
        "size": args.size,
        "sha256": args.sha256.lower(),
        "minOSVersion": "18.0",
    }

    existing_versions = [
        v for v in app.get("versions", [])
        if v.get("version") != args.version and int(v.get("size", 0)) > 0
    ]
    app["versions"] = [new_entry] + existing_versions

    # Keep appPermissions.privacy synchronized with Resources/Info.plist
    if args.info_plist.is_file():
        with args.info_plist.open("rb") as pf:
            plist_data = plistlib.load(pf)
        privacy = {
            k: str(v)
            for k, v in plist_data.items()
            if isinstance(k, str) and k.startswith("NS") and k.endswith("UsageDescription")
        }
        app.setdefault("appPermissions", {})["entitlements"] = []
        app["appPermissions"]["privacy"] = privacy

    args.apps_json.write_text(json.dumps(source, indent=2) + "\n", encoding="utf-8")
    print(f"Updated {args.apps_json} for version {args.version} ({args.size} bytes, sha256={args.sha256}).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
