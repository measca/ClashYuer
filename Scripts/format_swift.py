#!/usr/bin/env python3
"""Format or lint Swift sources using the pinned Xcode swift-format toolchain."""
from pathlib import Path
import os
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
process_environment = dict(os.environ)
if not process_environment.get('DEVELOPER_DIR') and Path('/Applications/Xcode.app/Contents/Developer').is_dir():
    process_environment['DEVELOPER_DIR'] = '/Applications/Xcode.app/Contents/Developer'
formatter = subprocess.check_output(['xcrun', '--find', 'swift-format'], env=process_environment, text=True).strip()
files = [root / 'Package.swift']
for directory in ['Sources', 'Tests']:
    files.extend(sorted((root / directory).rglob('*.swift')))
command = [formatter, 'lint', '--strict'] if '--check' in sys.argv else [formatter, 'format', '--in-place']
subprocess.run(command + ['--configuration', str(root / '.swift-format')] + [str(p) for p in files], env=process_environment, check=True)
