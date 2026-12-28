#!/bin/zsh
set -euo pipefail
app_path="${1:-.context/DerivedData/Build/Products/Release/FTPMount.app}"
binary="$app_path/Contents/MacOS/FTPMount"
extension_path="$app_path/Contents/PlugIns/FTPMountProvider.appex"
extension_binary="$extension_path/Contents/MacOS/FTPMountProvider"

for executable in "$binary" "$extension_binary"; do
  [[ "$(/usr/bin/lipo -archs "$executable")" == arm64 ]] || { echo "Expected an arm64-only binary: $executable" >&2; exit 1; }
  xcrun vtool -show-build "$executable" | awk '/minos/ { if ($2 != "27.0") exit 1; found=1 } END { if (!found) exit 1 }'
done
for bundle in "$app_path" "$extension_path"; do
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$bundle/Contents/Info.plist")" == 27.0 ]] || {
    echo "Expected minimum macOS 27.0: $bundle" >&2; exit 1
  }
done

echo "Verified the app and File Provider extension are Apple Silicon only and require macOS 27"
