#!/bin/bash
# Exercise the same Core ML models and asynchronous workers used by the video output.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(uname -m)" != arm64 || "$(uname -s)" != Darwin ]]; then
    echo "Requires Apple Silicon on macOS 15 or later" >&2
    exit 1
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/aroha-warmup.XXXXXXXX")
trap 'rm -r "$work"' EXIT
bundle="$work/Warm.app/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
cp -R models/prebuilt "$bundle/Resources/Neural"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Warm</string>
  <key>CFBundleIdentifier</key><string>win.aroha.tests.warmup</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
xcrun clang -O2 -Wall -Wextra -Werror -fno-objc-arc -fblocks -mmacosx-version-min=15 \
  -framework Foundation -framework CoreML -framework CoreVideo \
  -Iplugin/mpv-apple-engine tools/ane-warmup/Warmup.m -o "$bundle/MacOS/Warm"
"$bundle/MacOS/Warm"
