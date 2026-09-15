#!/bin/zsh
set -euo pipefail

project_root="${0:A:h:h}"
cd "$project_root"

xcodebuild \
  -project FTPMount.xcodeproj \
  -scheme FTPMount \
  -configuration Debug \
  -derivedDataPath .context/DerivedData \
  build
