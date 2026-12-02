#!/usr/bin/env python3
"""Verify or synchronize ClashYuer version metadata across ProductIdentity.json, Settings.swift, and Git tags."""
from __future__ import annotations

from pathlib import Path
import argparse
import json
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
IDENTITY_PATH = ROOT / "ProductIdentity.json"
SETTINGS_PATH = ROOT / "Sources/ClashYuerKit/Models/Settings.swift"

SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$")
SWIFT_VERSION_RE = re.compile(r'((?:(?:public|internal)\s+)?static\s+let\s+version\s*=\s*")([^"]+)(")')


def read_versions() -> tuple[dict, str]:
    identity = json.loads(IDENTITY_PATH.read_text(encoding="utf-8"))
    settings_text = SETTINGS_PATH.read_text(encoding="utf-8")
    match = SWIFT_VERSION_RE.search(settings_text)
    if not match:
        raise SystemExit(f"Could not locate ProductInfo.version in {SETTINGS_PATH}")
    return identity, match.group(2)


def normalize_tag(raw: str) -> str:
    cleaned = raw.strip()
    if cleaned.startswith("refs/tags/"):
        cleaned = cleaned[len("refs/tags/") :]
    if cleaned.startswith("v"):
        cleaned = cleaned[1:]
    return cleaned


def cmd_check(expected_tag: str | None) -> None:
    identity, swift_version = read_versions()
    json_version = str(identity.get("version", "")).strip()
    if not SEMVER_RE.match(json_version):
        raise SystemExit(f"Invalid version in ProductIdentity.json: {json_version!r}")
    if json_version != swift_version:
        raise SystemExit(
            f"Version mismatch: ProductIdentity.json={json_version!r} vs Settings.swift={swift_version!r}"
        )
    if expected_tag:
        tag_version = normalize_tag(expected_tag)
        if tag_version != json_version:
            raise SystemExit(
                f"Git tag version {tag_version!r} (from {expected_tag!r}) does not match codebase version {json_version!r}"
            )
    print(f"OK: ClashYuer version {json_version} (build {identity.get('build')})")


def cmd_set(new_version: str, new_build: str | None) -> None:
    version = normalize_tag(new_version)
    if not SEMVER_RE.match(version):
        raise SystemExit(f"Invalid semantic version: {version!r}")

    identity = json.loads(IDENTITY_PATH.read_text(encoding="utf-8"))
    identity["version"] = version
    if new_build is not None:
        if not new_build.isdigit() or int(new_build) < 1:
            raise SystemExit(f"Build number must be a positive integer, got {new_build!r}")
        identity["build"] = new_build
    IDENTITY_PATH.write_text(json.dumps(identity, indent=2) + "\n", encoding="utf-8")

    settings_text = SETTINGS_PATH.read_text(encoding="utf-8")
    updated_settings, count = SWIFT_VERSION_RE.subn(rf"\g<1>{version}\g<3>", settings_text, count=1)
    if count != 1:
        raise SystemExit(f"Expected exactly 1 ProductInfo.version definition in {SETTINGS_PATH}, found {count}")
    SETTINGS_PATH.write_text(updated_settings, encoding="utf-8")
    print(f"Updated ClashYuer version to {version} (build {identity.get('build')})")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--check", nargs="?", const="", metavar="TAG", help="Verify version consistency (optionally against a git tag)")
    group.add_argument("--set", metavar="VERSION", help="Set version in both ProductIdentity.json and Settings.swift")
    parser.add_argument("--build", metavar="BUILD", help="Optional build number when using --set")
    args = parser.parse_args()

    if args.set is not None:
        cmd_set(args.set, args.build)
    else:
        cmd_check(args.check or None)


if __name__ == "__main__":
    main()
