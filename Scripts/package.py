#!/usr/bin/env python3
"""Package exact SwiftPM outputs and run read-only checks without starting the application graph or installing services."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import time

from package_signing import verify_all_macho_binaries, verify_apple_signing


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open('rb') as handle:
        while True:
            chunk = handle.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()

root = Path(__file__).resolve().parent.parent
identity = json.loads((root / 'ProductIdentity.json').read_text())
bin_dir = Path(os.environ['CY_BIN_DIR']).resolve(strict=True)
variant = os.environ.get('CY_PACKAGE_VARIANT', 'production')
if variant not in ('production', 'acceptance'):
    raise SystemExit('Unknown package variant.')
dist = root / 'dist'
if variant == 'acceptance':
    dist = dist / 'acceptance'
dist.mkdir(parents=True, exist_ok=True)
final_app = dist / (identity['name'] + '.app')
stage_dir = Path(tempfile.mkdtemp(prefix='ClashYuer-app-stage-', dir=dist))
app = stage_dir / (identity['name'] + '.app')
contents = app / 'Contents'
for name in ['MacOS', 'Resources', 'Library/HelperTools', 'Library/LaunchDaemons']:
    (contents / name).mkdir(parents=True)

MINIMUM_MACOS_VERSION = '15.0'


def resolve_macos_sdk_version() -> str:
    sdk_ver = subprocess.check_output(
        ['xcrun', '--sdk', 'macosx', '--show-sdk-version'],
        text=True,
    ).strip()
    major = int(sdk_ver.split('.', 1)[0])
    if major < 26:
        raise SystemExit(f'Expected macOS 26+ SDK for native UI behavior, got {sdk_ver!r}')
    return sdk_ver


def stamp_macho_build_version(binary_path: Path, minos: str, sdk_version: str) -> None:
    """Ensure SwiftPM swiftbuild executables carry the active Xcode SDK in LC_BUILD_VERSION."""
    build_info = subprocess.check_output(
        ['xcrun', 'vtool', '-show-build', str(binary_path)],
        text=True,
    )
    tools = re.findall(r'^\s*tool\s+(\S+)\s*\n\s*version\s+(\S+)', build_info, re.MULTILINE)
    subprocess.run(
        ['/usr/bin/codesign', '--remove-signature', str(binary_path)],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    cmd = ['xcrun', 'vtool', '-set-build-version', 'macos', minos, sdk_version]
    for tool_name, tool_ver in tools:
        lowered = tool_name.lower()
        if lowered in ('clang', 'swift', 'ld', 'lld'):
            cmd += ['-tool', lowered, tool_ver]
    cmd += ['-replace', '-output', str(binary_path), str(binary_path)]
    subprocess.run(cmd, check=True)
    os.chmod(binary_path, 0o755)


main_exec_src = bin_dir / identity['executable']
helper_exec_src = bin_dir / identity['helperExecutable']
main_exec_dst = contents / 'MacOS' / identity['executable']
helper_exec_dst = contents / 'Library/HelperTools' / identity['helperExecutable']
shutil.copy2(main_exec_src, main_exec_dst)
shutil.copy2(helper_exec_src, helper_exec_dst)
active_sdk_version = resolve_macos_sdk_version()
stamp_macho_build_version(main_exec_dst, MINIMUM_MACOS_VERSION, active_sdk_version)
stamp_macho_build_version(helper_exec_dst, MINIMUM_MACOS_VERSION, active_sdk_version)

for target in ['ClashYuerKit']:
    name = 'ClashYuer_' + target + '.bundle'
    source = bin_dir / name
    if not source.is_dir():
        raise SystemExit('Missing exact resource bundle: ' + str(source))
    shutil.copytree(source, contents / 'Resources' / name)

info = {
    'CFBundleName': identity['name'],
    'CFBundleDisplayName': identity['name'],
    'CFBundleIdentifier': identity['bundleIdentifier'],
    'CFBundleExecutable': identity['executable'],
    'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': identity['version'],
    'CFBundleVersion': identity['build'],
    'LSMinimumSystemVersion': MINIMUM_MACOS_VERSION,
    'LSUIElement': True,
    'NSPrincipalClass': 'NSApplication',
    'NSHighResolutionCapable': True,
    'CFBundleIconFile': identity['name'],
    'CFBundleDevelopmentRegion': 'zh-Hans',
    'CFBundleLocalizations': ['zh-Hans', 'en'],
    # Enforce ATS globally for public endpoints while allowing local/LAN networking.
    'NSAppTransportSecurity': {
        'NSAllowsLocalNetworking': True,
    },
}
(contents / 'Info.plist').write_bytes(plistlib.dumps(info))

logo = root / 'Assets/ClashYuerLogo.png'
with tempfile.TemporaryDirectory(prefix='ClashYuer-package-icon-') as directory:
    iconset = Path(directory) / 'ClashYuer.iconset'
    iconset.mkdir()
    icon_jobs = []
    for logical_size in [16, 32, 128, 256, 512]:
        for scale in [1, 2]:
            pixels = logical_size * scale
            suffix = '@2x' if scale == 2 else ''
            output = iconset / f'icon_{logical_size}x{logical_size}{suffix}.png'
            icon_jobs.append((pixels, output))

    def _render_icon(job: tuple[int, Path]) -> None:
        pixels, output = job
        subprocess.run(
            ['sips', '--resampleHeightWidth', str(pixels), str(pixels), str(logo), '--out', str(output)],
            stdout=subprocess.DEVNULL,
            check=True)

    with ThreadPoolExecutor(max_workers=min(len(icon_jobs), os.cpu_count() or 4)) as pool:
        list(pool.map(_render_icon, icon_jobs))

    subprocess.run(['iconutil', '--convert', 'icns', '--output', str(contents / 'Resources' / (identity['name'] + '.icns')),
                    str(iconset)], check=True)

shutil.copytree(root / 'Licenses', contents / 'Resources' / 'Licenses')

# launchd resolves BundleProgram relative to this signed app. Packaging never registers it.
daemon = {
    'Label': identity['helperIdentifier'],
    'BundleProgram': 'Contents/Library/HelperTools/' + identity['helperExecutable'],
    'ProgramArguments': [identity['helperExecutable']],
    'MachServices': {identity['helperIdentifier']: True},
    'AssociatedBundleIdentifiers': [identity['bundleIdentifier']],
    'EnablePressuredExit': True,
    'RunAtLoad': False,
}
(contents / 'Library/LaunchDaemons' / (identity['helperIdentifier'] + '.plist')).write_bytes(plistlib.dumps(daemon))

# A real signing identity is an explicit release input. Ad-hoc builds retain Hardened Runtime
# (`--options runtime`) for security parity and report Developer ID signing as local-development.
signing_identity = '-' if variant == 'acceptance' else os.environ.get('CY_SIGNING_IDENTITY', '-').strip()
if not signing_identity:
    raise SystemExit('CY_SIGNING_IDENTITY cannot be empty')


def sign(path, identifier=None):
    command = ['codesign', '--force', '--sign', signing_identity, '--options', 'runtime']
    require_timestamp = (
        os.environ.get('CY_REQUIRE_TIMESTAMP', '') == '1'
        or 'Developer ID' in signing_identity
    )
    if signing_identity != '-':
        command += ['--timestamp'] if require_timestamp else ['--timestamp=none']
    if identifier:
        command += ['--identifier', identifier]
    subprocess.run(command + [str(path)], check=True)


try:
    # Sign nested helper executable inside-out, then seal the top-level .app bundle once.
    sign(contents / 'Library/HelperTools' / identity['helperExecutable'], identity['helperIdentifier'])
    sign(app, identity['bundleIdentifier'])

    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(app)], check=True)
    signing = {'signing': 'ad-hoc-development'}
    if signing_identity != '-':
        codesign_details = verify_all_macho_binaries(app, identity, require_timestamp=False)
        signing_mode, team_id = verify_apple_signing(app, identity, precomputed_details=codesign_details)
        if signing_mode == 'signed-release':
            for rel, details in codesign_details.items():
                if 'Timestamp=' not in details:
                    raise SystemExit(f'{rel} is missing secure timestamp on signed release build.')
        signing = {'signing': signing_mode, 'teamIdentifier': team_id}
    else:
        verify_all_macho_binaries(app, identity, require_timestamp=False)

    # Both checks return before creating NSApplication or any platform/data adapter.
    binary = contents / 'MacOS' / identity['executable']
    version_out = subprocess.check_output([str(binary), '--version'], text=True).strip()
    expected_version = f"{identity['name']} {identity['version']}"
    if version_out != expected_version:
        raise SystemExit(f'Unexpected --version output: {version_out!r} != {expected_version!r}')
    resource_check = subprocess.check_output([str(binary), '--verify-resources'], text=True)
    resource_report = json.loads(resource_check)

    backup_app = stage_dir / (identity['name'] + '.previous.app')
    if final_app.exists():
        final_app.replace(backup_app)
    try:
        app.replace(final_app)
    except BaseException:
        if backup_app.exists() and not final_app.exists():
            backup_app.replace(final_app)
        raise
    app = final_app
finally:
    shutil.rmtree(stage_dir, ignore_errors=True)

manifest = [
    {'path': p.relative_to(app).as_posix(), 'sha256': sha256_file(p)}
    for p in sorted(app.rglob('*'))
    if p.is_file() and not p.is_symlink()
]

signed = signing['signing'] in ('signed-release', 'signed-development')
tag = 'acceptance' if variant == 'acceptance' else 'signed' if signed else 'development'
archive = dist / f"{identity['name']}-{tag}.zip"
with tempfile.TemporaryDirectory(prefix='ClashYuer-archive-', dir=dist) as stage:
    temp_zip = Path(stage) / archive.name
    subprocess.run(
        ['/usr/bin/ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(app), str(temp_zip)],
        check=True)
    temp_zip.replace(archive)

archive_sha = sha256_file(archive)
(dist / f'{archive.name}.sha256').write_text(f'{archive_sha}  {archive.name}\n')

extra_manifest = {}
if variant == 'production':
    stable_zip = dist / f"{identity['name']}.zip"
    shutil.copy2(archive, stable_zip)
    (dist / f'{stable_zip.name}.sha256').write_text(f'{archive_sha}  {stable_zip.name}\n')

    dmg_path = dist / f"{identity['name']}.dmg"
    with tempfile.TemporaryDirectory(prefix='ClashYuer-dmg-', dir=dist) as dmg_stage:
        dmg_src = Path(dmg_stage) / 'src'
        dmg_src.mkdir()
        subprocess.run(['/usr/bin/ditto', str(app), str(dmg_src / app.name)], check=True)
        (dmg_src / 'Applications').symlink_to('/Applications')
        temp_dmg = Path(dmg_stage) / dmg_path.name
        for attempt in range(3):
            result = subprocess.run(
                [
                    '/usr/bin/hdiutil', 'create',
                    '-volname', identity['name'],
                    '-srcfolder', str(dmg_src),
                    '-ov', '-format', 'UDZO',
                    str(temp_dmg),
                ],
                capture_output=True,
                text=True,
            )
            if result.returncode == 0:
                break
            if attempt == 2:
                raise SystemExit(f'hdiutil create failed: {(result.stderr or result.stdout).strip()}')
            time.sleep(1.5)
        temp_dmg.replace(dmg_path)

    dmg_sha = sha256_file(dmg_path)
    (dist / f'{dmg_path.name}.sha256').write_text(f'{dmg_sha}  {dmg_path.name}\n')
    extra_manifest = {
        'releaseArchive': stable_zip.name,
        'dmg': dmg_path.name,
        'dmgSHA256': dmg_sha,
    }

(dist / 'package-manifest.json').write_text(json.dumps({
    'identity': identity,
    'variant': variant,
    **signing,
    'archive': archive.name,
    'archiveSHA256': archive_sha,
    **extra_manifest,
    'resourceVerification': resource_report,
    'files': manifest,
}, indent=2) + '\n')
print(app)
print(archive)
