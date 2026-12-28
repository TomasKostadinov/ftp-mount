#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

build_options=()
if [[ "${FTP_UNSIGNED_BUILD:-0}" == 1 ]]; then
  build_options+=(CODE_SIGNING_ALLOWED=NO)
elif [[ -f Configuration/Signing.xcconfig ]]; then
  build_options+=(-allowProvisioningUpdates)
fi

xcodebuild \
  -project FTPMount.xcodeproj \
  -scheme FTPMount \
  -configuration "${1:-Release}" \
  -destination 'generic/platform=macOS' \
  -derivedDataPath .context/DerivedData \
  "${build_options[@]}" \
  build

if [[ "${FTP_UNSIGNED_BUILD:-0}" != 1 && -f Configuration/Signing.xcconfig ]]; then
  # A build can finish after updating a profile without resealing a cached extension.
  # Treat that as a failed build rather than handing off an invalid signed bundle.
  codesign --verify --deep --strict \
    ".context/DerivedData/Build/Products/${1:-Release}/FTPMount.app"
fi
