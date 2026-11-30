#!/bin/zsh
set -euo pipefail
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
cd "${0:A:h:h}"
export CY_PACKAGE_VARIANT="${CY_PACKAGE_VARIANT:-production}"
CY_BIN_DIR=$(swift build -c release --show-bin-path)
rm -rf "${CY_BIN_DIR}/ClashYuer_ClashYuerKit.bundle"
swift build -c release
export CY_BIN_DIR
python3 Scripts/package.py
