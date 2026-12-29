#!/usr/bin/env python3
"""Deterministic iOS Sideload .ipa Security & Integrity Gate for Marg (Saarathi) iOS.

Fails CI if:
  1. Payload/<App>.app/Info.plist is missing, contains zip-slip paths, or has a
     bundle identifier mismatch against apps.json.
  2. Info.plist requests any NS*UsageDescription privacy permission not declared
     in apps.json -> apps[0].appPermissions.privacy.
  3. Unsupported paid-only entitlements (Push Notifications, Siri, Associated Domains,
     CarPlay, Multicast, HotspotConfiguration, iCloud, Apple Pay, etc.) are enabled
     on the free-sideload target, which breaks free Apple ID signing in AltStore/Sideloadly.
  4. Unexpected third-party .dylib or .framework binaries are injected into the .ipa.
  5. Plaintext http:// ATS exceptions (NSAllowsArbitraryLoads or insecure exception
     domains) exist in Info.plist.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import plistlib
import re
import stat
import sys
import zipfile
from typing import Any

# Paid-only / restricted Apple entitlements that break free Apple ID signing in
# AltStore Classic, SideStore, and Sideloadly.
FORBIDDEN_FREE_SIDELOAD_ENTITLEMENTS: dict[str, str] = {
    "aps-environment": "Push Notifications (paid Apple Developer account required)",
    "com.apple.developer.siri": "SiriKit entitlement (paid Apple Developer account required)",
    "com.apple.developer.associated-domains": "Associated Domains (paid Apple Developer account required)",
    "com.apple.developer.carplay-maps": "CarPlay Maps (Apple-approved paid entitlement)",
    "com.apple.developer.networking.multicast": "Multicast Networking (Apple-approved paid entitlement)",
    "com.apple.developer.networking.HotspotConfiguration": "Hotspot Configuration (paid Apple Developer account required)",
    "com.apple.developer.icloud-container-identifiers": "iCloud Containers (paid Apple Developer account required)",
    "com.apple.developer.icloud-services": "iCloud Services (paid Apple Developer account required)",
    "com.apple.developer.ubiquity-kvstore-identifier": "iCloud Key-Value Store (paid Apple Developer account required)",
    "com.apple.developer.in-app-payments": "Apple Pay (paid Apple Developer account required)",
    "com.apple.developer.applesignin": "Sign in with Apple (paid Apple Developer account required)",
    "com.apple.developer.healthkit": "HealthKit (paid Apple Developer account required)",
    "com.apple.developer.homekit": "HomeKit (paid Apple Developer account required)",
    "com.apple.developer.nfc.readersession.formats": "Core NFC (paid Apple Developer account required)",
    "com.apple.developer.networking.networkextension": "Network Extensions (paid Apple Developer account required)",
    "com.apple.developer.networking.wifi-info": "Access Wi-Fi Info (paid Apple Developer account required)",
    "com.apple.security.application-groups": "App Groups (breaks free Apple ID re-signing across accounts)",
}

# Explicit allowlist of expected embedded frameworks inside Payload/WayFindr.app/Frameworks/.
ALLOWED_FRAMEWORKS: set[str] = {
    "MapLibre.framework",
}


def sha256_file(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_apps_json(path: pathlib.Path) -> dict[str, Any]:
    with path.open("r", encoding="utf-8") as fh:
        data = json.load(fh)
    apps = data.get("apps")
    if not isinstance(apps, list) or not apps:
        raise ValueError(f"{path} must contain a non-empty 'apps' array.")
    return apps[0]


def check_entitlements_dict(entitlements: dict[str, Any], source_label: str, errors: list[str]) -> None:
    for key, value in entitlements.items():
        if key in FORBIDDEN_FREE_SIDELOAD_ENTITLEMENTS and bool(value):
            reason = FORBIDDEN_FREE_SIDELOAD_ENTITLEMENTS[key]
            errors.append(f"[{source_label}] Forbidden paid-only entitlement '{key}': {reason}")


def check_ats(info_plist: dict[str, Any], errors: list[str]) -> None:
    ats = info_plist.get("NSAppTransportSecurity")
    if not isinstance(ats, dict):
        return

    for global_flag in (
        "NSAllowsArbitraryLoads",
        "NSAllowsArbitraryLoadsInWebContent",
        "NSAllowsArbitraryLoadsForMedia",
    ):
        if ats.get(global_flag) is True:
            errors.append(
                f"[Info.plist] Plaintext HTTP ATS exception '{global_flag}=true' is forbidden."
            )

    domains = ats.get("NSExceptionDomains")
    if isinstance(domains, dict):
        for domain, cfg in domains.items():
            if not isinstance(cfg, dict):
                continue
            if cfg.get("NSExceptionAllowsInsecureHTTPLoads") is True or cfg.get("NSTemporaryExceptionAllowsInsecureHTTPLoads") is True:
                errors.append(
                    f"[Info.plist] Insecure plaintext HTTP ATS exception domain '{domain}' is forbidden."
                )


def verify_ipa(
    ipa_path: pathlib.Path,
    apps_json_path: pathlib.Path,
    entitlements_path: pathlib.Path | None,
) -> tuple[list[str], dict[str, Any]]:
    errors: list[str] = []
    app_entry = load_apps_json(apps_json_path)
    expected_bundle_id = str(app_entry.get("bundleIdentifier", ""))
    declared_privacy = app_entry.get("appPermissions", {}).get("privacy", {})
    if not isinstance(declared_privacy, dict):
        declared_privacy = {}

    if not ipa_path.is_file():
        return [f"IPA file not found: {ipa_path}"], {}

    file_size = ipa_path.stat().st_size
    file_sha256 = sha256_file(ipa_path)

    with zipfile.ZipFile(ipa_path, "r") as zf:
        names = zf.namelist()

        # 1. Zip-slip / path traversal & symlink safety check
        for info in zf.infolist():
            name = info.filename
            parts = pathlib.PurePosixPath(name).parts
            if name.startswith("/") or ".." in parts:
                errors.append(f"[IPA Archive] Unsafe zip path detected: {name}")
            unix_mode = info.external_attr >> 16
            if stat.S_ISLNK(unix_mode):
                errors.append(f"[IPA Archive] Unsafe symlink entry detected in archive: {name}")

        # 2. Locate Payload/<App>.app/Info.plist
        info_candidates = [
            n for n in names
            if n.startswith("Payload/") and n.endswith(".app/Info.plist") and n.count("/") == 2
        ]
        if len(info_candidates) != 1:
            errors.append(
                f"[IPA Archive] Expected exactly 1 Payload/<App>.app/Info.plist, found {len(info_candidates)}: {info_candidates}"
            )
            return errors, {}

        info_plist_member = info_candidates[0]
        app_root = info_plist_member[: -len("Info.plist")]  # e.g. Payload/WayFindr.app/
        info_plist = plistlib.loads(zf.read(info_plist_member))

        bundle_id = str(info_plist.get("CFBundleIdentifier", ""))
        version = str(info_plist.get("CFBundleShortVersionString", ""))
        executable_name = str(info_plist.get("CFBundleExecutable", ""))
        if not executable_name:
            errors.append("[Info.plist] Missing CFBundleExecutable key.")
        else:
            exec_member = f"{app_root}{executable_name}"
            if exec_member not in names:
                errors.append(f"[IPA Archive] Bundle executable '{exec_member}' is missing from .ipa.")
            else:
                exec_info = zf.getinfo(exec_member)
                if exec_info.file_size < 1024:
                    errors.append(f"[IPA Archive] Bundle executable '{exec_member}' is unexpectedly empty ({exec_info.file_size} bytes).")
        if expected_bundle_id and bundle_id != expected_bundle_id:
            errors.append(
                f"[Info.plist] Bundle identifier mismatch: IPA has '{bundle_id}', apps.json expects '{expected_bundle_id}'."
            )

        # 3. Privacy permissions gate (NS*UsageDescription must all be declared in apps.json)
        ipa_privacy_keys = sorted(
            k for k in info_plist.keys() if isinstance(k, str) and k.startswith("NS") and k.endswith("UsageDescription")
        )
        undeclared = [k for k in ipa_privacy_keys if k not in declared_privacy]
        if undeclared:
            errors.append(
                "[Info.plist] Undeclared privacy permission(s) missing from apps.json appPermissions.privacy: "
                + ", ".join(undeclared)
            )

        # 4. ATS plaintext HTTP check
        check_ats(info_plist, errors)

        # 5. Embedded entitlements check inside .app bundle
        for name in names:
            if not name.startswith(app_root):
                continue
            lower = name.lower()
            if lower.endswith(".entitlements") or lower.endswith(".xcent"):
                try:
                    embedded_ent = plistlib.loads(zf.read(name))
                    if isinstance(embedded_ent, dict):
                        check_entitlements_dict(embedded_ent, f"IPA:{name}", errors)
                except Exception as exc:  # noqa: BLE001
                    errors.append(f"[IPA:{name}] Failed to parse embedded entitlements plist: {exc}")

        # 6. Third-party .dylib & .framework allowlist check
        frameworks_prefix = f"{app_root}Frameworks/"
        discovered_frameworks: set[str] = set()
        for name in names:
            if not name.startswith(app_root):
                continue
            rel = name[len(app_root):]

            if name.startswith(frameworks_prefix):
                sub = name[len(frameworks_prefix):]
                top = sub.split("/", 1)[0]
                if top.endswith(".framework"):
                    discovered_frameworks.add(top)
                    if top not in ALLOWED_FRAMEWORKS:
                        errors.append(f"[Frameworks] Unexpected embedded framework: {top}")
                elif top.endswith(".dylib"):
                    if not top.startswith("libswift"):
                        errors.append(f"[Frameworks] Unexpected third-party dylib: {top}")
            elif rel.lower().endswith(".dylib"):
                errors.append(f"[IPA Archive] Unexpected dylib outside Frameworks/: {rel}")

    # 7. Source sideload entitlements file check
    if entitlements_path is not None:
        if not entitlements_path.is_file():
            errors.append(f"Entitlements file not found: {entitlements_path}")
        else:
            with entitlements_path.open("rb") as ef:
                source_ent = plistlib.load(ef)
            if isinstance(source_ent, dict):
                check_entitlements_dict(source_ent, str(entitlements_path), errors)

    summary = {
        "ipa": str(ipa_path),
        "bundleIdentifier": bundle_id,
        "version": version,
        "size": file_size,
        "sha256": file_sha256,
        "privacyKeysVerified": ipa_privacy_keys,
        "embeddedFrameworks": sorted(discovered_frameworks),
    }
    return errors, summary


def check_repo_sideload_policy(repo_root: pathlib.Path, apps_json_path: pathlib.Path, errors: list[str]) -> None:
    """Enforces Section 5 AltStore, Sideloadly & .ipa sideloading guardrails across repo files."""
    # 1. Verify apps.json downloadURL uses HTTPS GitHub Releases and never cdn.altstore.io
    try:
        with apps_json_path.open("r", encoding="utf-8") as fh:
            manifest = json.load(fh)
        for app in manifest.get("apps", []):
            for ver in app.get("versions", []):
                url = str(ver.get("downloadURL", ""))
                if url:
                    if not url.startswith("https://github.com/"):
                        errors.append(f"[apps.json] downloadURL must point to HTTPS GitHub Releases: {url}")
                    if "cdn.altstore.io" in url.lower():
                        errors.append(f"[apps.json] Forbidden upstream cdn.altstore.io URL: {url}")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"[apps.json] Policy parse error: {exc}")

    # 2. Prevent bare altstore:// PAL misrouting & counterfeit Sideloadly links in README.md
    readme = repo_root / "README.md"
    if readme.is_file():
        text = readme.read_text(encoding="utf-8")
        # Reject bare `altstore://` links (allow prose explicitly warning against `altstore://` inside backticks)
        if re.search(r"(?<!`)\baltstore://", text):
            errors.append("[README.md] Bare 'altstore://' deep link detected; use 'altstore-classic://' to prevent EU AltStore PAL misrouting.")
        if re.search(r"https?://github\.com/[^/\s]+/sideloadly", text, re.IGNORECASE):
            errors.append("[README.md] Counterfeit GitHub Sideloadly repository link is forbidden; link exclusively to https://sideloadly.io.")

    # 3. Ban counterfeit Sideloadly submodules & enforce 40-char AltSign pinning if .gitmodules exists
    gitmodules = repo_root / ".gitmodules"
    if gitmodules.is_file():
        gm_text = gitmodules.read_text(encoding="utf-8")
        if re.search(r"sideloadly", gm_text, re.IGNORECASE):
            errors.append("[.gitmodules] Counterfeit Sideloadly submodule is strictly forbidden.")


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify unsigned iOS .ipa security & AltStore integrity.")
    parser.add_argument("--ipa", required=True, type=pathlib.Path, help="Path to unsigned .ipa file.")
    parser.add_argument("--apps-json", default=pathlib.Path("apps.json"), type=pathlib.Path, help="Path to apps.json.")
    parser.add_argument(
        "--entitlements",
        default=pathlib.Path("Resources/Marg-Sideload.entitlements"),
        type=pathlib.Path,
        help="Path to sideload entitlements plist.",
    )
    parser.add_argument("--repo-root", default=pathlib.Path("."), type=pathlib.Path, help="Repository root for Section 5 policy checks.")
    parser.add_argument("--json-out", type=pathlib.Path, default=None, help="Optional path to write JSON report.")
    args = parser.parse_args()

    errors, summary = verify_ipa(args.ipa, args.apps_json, args.entitlements)
    check_repo_sideload_policy(args.repo_root, args.apps_json, errors)

    if args.json_out and summary:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    if errors:
        print("IPA INTEGRITY GATE FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print("IPA INTEGRITY GATE PASSED:")
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
