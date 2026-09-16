#!/bin/zsh
set -euo pipefail
app_path="${1:-.context/DerivedData/Build/Products/Release/FTPMount.app}"
binary="$app_path/Contents/MacOS/FTPMount"
[[ "$(/usr/bin/lipo -archs "$binary")" == arm64 ]] || { echo "Expected an arm64-only app" >&2; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app_path/Contents/Info.plist")" == 27.0 ]] || {
  echo "Expected minimum macOS 27.0" >&2; exit 1
}
xcrun vtool -show-build "$binary" | awk '/minos/ { if ($2 != "27.0") exit 1; found=1 } END { if (!found) exit 1 }'
echo "Verified Apple Silicon only; minimum macOS 27 in both app metadata and executable"
