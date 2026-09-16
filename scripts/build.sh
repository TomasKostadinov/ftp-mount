#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

xcodebuild \
  -project FTPMount.xcodeproj \
  -scheme FTPMount \
  -configuration "${1:-Release}" \
  -destination 'generic/platform=macOS' \
  -derivedDataPath .context/DerivedData \
  build
