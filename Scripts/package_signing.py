"""Verify code signing and Mach-O inventory across all executables inside ClashYuer.app."""
from __future__ import annotations

from pathlib import Path
import re
import subprocess

MACHO_MAGICS = {
    b'\xfe\xed\xfa\xce',  # MH_MAGIC
    b'\xce\xfa\xed\xfe',  # MH_CIGAM
    b'\xfe\xed\xfa\xcf',  # MH_MAGIC_64
    b'\xcf\xfa\xed\xfe',  # MH_CIGAM_64
    b'\xca\xfe\xba\xbe',  # FAT_MAGIC
    b'\xbe\xba\xfe\xca',  # FAT_CIGAM
    b'\xca\xfe\xba\xbf',  # FAT_MAGIC_64
    b'\xbf\xba\xfe\xca',  # FAT_CIGAM_64
}

HARDENED_RUNTIME_RE = re.compile(
    r'^CodeDirectory\b.*flags=0x[0-9a-fA-F]+\([^)]*\bruntime\b', re.MULTILINE
)

DEVELOPER_ID_OID = '1.2.840.113635.100.6.1.13'
APPLE_DEVELOPMENT_OID = '1.2.840.113635.100.6.1.2'
NO_GET_TASK_ALLOW_CLAUSE = '!(entitlement["com.apple.security.get-task-allow"] exists)'


def is_macho_file(path: Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    try:
        with path.open('rb') as f:
            magic = f.read(4)
        return magic in MACHO_MAGICS
    except OSError:
        return False


def _inspect_codesign(path: Path) -> str:
    try:
        return subprocess.run(
            ['/usr/bin/codesign', '--display', '--verbose=4', str(path)],
            text=True, capture_output=True, check=True).stderr
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or str(exc)).strip()
        raise SystemExit(f'codesign display failed for {path}: {detail}') from exc


def verify_all_macho_binaries(bundle: Path, identity: dict, require_timestamp: bool = False) -> dict[str, str]:
    bundle_root = bundle.resolve(strict=True)
    expected = {
        f"Contents/MacOS/{identity['executable']}",
        f"Contents/Library/HelperTools/{identity['helperExecutable']}",
    }
    found = set()
    for p in bundle.rglob('*'):
        rel = p.relative_to(bundle).as_posix()
        if p.is_symlink():
            try:
                resolved = p.resolve(strict=True)
            except OSError as exc:
                raise SystemExit(f'Dangling symlink inside bundle ({rel}): {exc}') from exc
            if not resolved.is_relative_to(bundle_root):
                raise SystemExit(f'Symlink escapes bundle root ({rel} -> {resolved})')
            if is_macho_file(resolved):
                raise SystemExit(f'Unexpected symlink to Mach-O binary inside bundle: {rel}')
            continue
        if is_macho_file(p):
            found.add(rel)

    unexpected = found - expected
    missing = expected - found
    if unexpected:
        raise SystemExit(f'Unexpected Mach-O binary(ies) found inside bundle: {sorted(unexpected)}')
    if missing:
        raise SystemExit(f'Missing expected Mach-O binary(ies) inside bundle: {sorted(missing)}')

    details_by_rel: dict[str, str] = {}
    for rel in sorted(found):
        target = bundle / rel
        try:
            subprocess.run(
                ['/usr/bin/codesign', '--verify', '--strict', str(target)],
                capture_output=True, text=True, check=True)
        except subprocess.CalledProcessError as exc:
            detail = (exc.stderr or exc.stdout or str(exc)).strip()
            raise SystemExit(f'codesign verify failed for {rel}: {detail}') from exc
        details = _inspect_codesign(target)
        details_by_rel[rel] = details
        if not HARDENED_RUNTIME_RE.search(details):
            raise SystemExit(f'{rel} is missing Hardened Runtime flag.')
        if require_timestamp and 'Timestamp=' not in details:
            raise SystemExit(f'{rel} is missing secure timestamp on signed release build.')
        build_info = subprocess.check_output(
            ['xcrun', 'vtool', '-show-build', str(target)],
            text=True,
        )
        minos_match = re.search(r'^\s*minos\s+(\S+)$', build_info, re.MULTILINE)
        sdk_match = re.search(r'^\s*sdk\s+(\S+)$', build_info, re.MULTILINE)
        if not minos_match or minos_match.group(1) != '15.0':
            found_minos = minos_match.group(1) if minos_match else None
            raise SystemExit(f'{rel} has unexpected LC_BUILD_VERSION minos={found_minos!r} (expected 15.0).')
        if not sdk_match or int(sdk_match.group(1).split('.', 1)[0]) < 26:
            found_sdk = sdk_match.group(1) if sdk_match else None
            raise SystemExit(f'{rel} has unexpected LC_BUILD_VERSION sdk={found_sdk!r} (expected >= 26.0).')
    return details_by_rel


def verify_apple_signing(
    bundle: Path,
    identity: dict,
    precomputed_details: dict[str, str] | None = None,
) -> tuple[str, str]:
    app_identifier = identity['bundleIdentifier']
    helper_rel = f"Contents/Library/HelperTools/{identity['helperExecutable']}"
    helper_identifier = identity['helperIdentifier']
    helper = bundle / helper_rel

    teams = []
    modes = set()
    for path, identifier, rel_key in (
        (bundle, app_identifier, f"Contents/MacOS/{identity['executable']}"),
        (helper, helper_identifier, helper_rel),
    ):
        details = (precomputed_details or {}).get(rel_key) or _inspect_codesign(path)
        team = re.search(r'^TeamIdentifier=([A-Z0-9]{10})$', details, re.MULTILINE)
        if not team:
            raise SystemExit(f'{path.name} has no valid Apple Team Identifier.')
        team_id = team.group(1)

        dev_id_req = (
            f'=anchor apple generic and identifier "{identifier}" and '
            f'certificate leaf[subject.OU] = "{team_id}" and '
            f'certificate leaf[field.{DEVELOPER_ID_OID}] exists and {NO_GET_TASK_ALLOW_CLAUSE}'
        )
        apple_dev_req = (
            f'=anchor apple generic and identifier "{identifier}" and '
            f'certificate leaf[subject.OU] = "{team_id}" and '
            f'certificate leaf[field.{APPLE_DEVELOPMENT_OID}] exists and {NO_GET_TASK_ALLOW_CLAUSE}'
        )
        res = subprocess.run(
            ['/usr/bin/codesign', '--verify', '--strict', '-R', dev_id_req, str(path)],
            capture_output=True, text=True)
        if res.returncode == 0:
            modes.add('signed-release')
        else:
            dev_res = subprocess.run(
                ['/usr/bin/codesign', '--verify', '--strict', '-R', apple_dev_req, str(path)],
                capture_output=True, text=True)
            if dev_res.returncode != 0:
                detail = (dev_res.stderr or dev_res.stdout or 'requirement check failed').strip()
                raise SystemExit(
                    f'{path.name} failed both Developer ID and Apple Development signature checks: {detail}'
                )
            modes.add('signed-development')

        teams.append(team_id)

    if len(set(teams)) != 1:
        raise SystemExit('The application and Helper must share one Apple Team Identifier.')
    if len(modes) != 1:
        raise SystemExit('The application and Helper must use the same certificate class.')
    return next(iter(modes)), teams[0]


def verify_developer_id(bundle: Path, identity: dict) -> str:
    mode, team = verify_apple_signing(bundle, identity)
    if mode != 'signed-release':
        raise SystemExit('Expected Developer ID Application signing certificate.')
    return team
