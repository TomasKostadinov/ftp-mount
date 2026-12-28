#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"
mkdir -p .context
scratch=$(mktemp -d .context/sftp-sandbox.XXXXXX)
trap 'rm -rf -- "$scratch"' EXIT

app="$scratch/Probe.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Helpers"

cat > "$contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundleIdentifier</key><string>com.ftpmount.tests.sftp-sandbox</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF

cat > "$scratch/Entitlements.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.network.client</key><true/>
</dict></plist>
EOF

xcrun clang -target arm64-apple-macos27.0 Helpers/AskPass.c -o "$contents/Helpers/FTPMountAskPass"
xcrun swiftc -target arm64-apple-macos27.0 \
  FTPMount/FTPConnection.swift FTPMount/FTPClient.swift FTPMount/FTPCommandLog.swift \
  FTPMount/ProcessRunner.swift FTPMount/RemoteClient.swift Tests/SandboxIntegration/SFTPListing.swift \
  -o "$contents/MacOS/Probe"

codesign --force --sign - "$contents/Helpers/FTPMountAskPass"
codesign --force --sign - --entitlements "$scratch/Entitlements.plist" "$app"
"$contents/MacOS/Probe"
