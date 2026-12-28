#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"

fail() {
  print -u2 -- "$*"
  exit 1
}

publish=false
notes_file=
case ${1:-} in
  '') ;;
  --publish)
    (( $# <= 2 )) || fail 'Usage: scripts/release.sh [--publish [release-notes.md]]'
    publish=true
    notes_file=${2:-}
    if [[ -n "$notes_file" && ! -r "$notes_file" ]]; then fail "Cannot read $notes_file"; fi
    ;;
  *) fail 'Usage: scripts/release.sh [--publish [release-notes.md]]' ;;
esac

[[ -z "$(git status --porcelain --untracked-files=normal)" ]] || fail 'Commit the release changes before building.'
[[ "$(git rev-parse --is-shallow-repository)" == false ]] || fail 'Release builds require the full Git history.'
[[ -f Configuration/Signing.xcconfig ]] || fail 'Configure Configuration/Signing.xcconfig before building a release.'

commit=$(git rev-parse HEAD)
version=$(scripts/release-version.sh "$commit")
bundle_version=${version%-*}
build_number=$(git rev-list --count "$commit")
asset="FTPMount-$version-macOS-arm64.zip"

if $publish; then
  github_repo=$(gh repo view "$(git remote get-url origin)" --json nameWithOwner --jq .nameWithOwner)
  remote_tag=$(git ls-remote origin "refs/tags/$version" "refs/tags/$version^{}" | tail -n 1 | cut -f 1)
  [[ -z "$remote_tag" || "$remote_tag" == "$commit" ]] || fail "Tag $version already points to another commit."
  if draft=$(gh release view "$version" --repo "$github_repo" --json isDraft --jq .isDraft 2>/dev/null); then
    [[ "$draft" == true && "$remote_tag" == "$commit" ]] || fail "Release $version already exists. Check its tag and publication status."
  fi
fi

mkdir -p .context/releases
output=$(mktemp -d "$repo_dir/.context/releases/$version.XXXXXX")
source_dir="$output/source"
mkdir "$source_dir"
git archive "$commit" | tar -xf - -C "$source_dir"
cp Configuration/Signing.xcconfig "$source_dir/Configuration/Signing.xcconfig"
print -r -- "Building $version from $commit. Build files and logs are in $output"

make_export_options() {
  local destination=$1
  cat > "$output/$destination.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>$destination</string>
    <key>signingStyle</key><string>automatic</string>
    <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
EOF
}

run_xcode() {
  local log_file=$1
  shift
  if ! xcodebuild "$@" > "$output/$log_file" 2>&1; then
    tail -n 25 "$output/$log_file" >&2
    fail "Xcode failed. See $output/$log_file"
  fi
}

archive="$output/FTPMount.xcarchive"
run_xcode archive.log -project "$source_dir/FTPMount.xcodeproj" -scheme FTPMount \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$repo_dir/.context/ReleaseDerivedData" -archivePath "$archive" \
  -allowProvisioningUpdates ENABLE_HARDENED_RUNTIME=YES \
  "MARKETING_VERSION=$bundle_version" "CURRENT_PROJECT_VERSION=$build_number" archive

make_export_options upload
make_export_options export
print 'Submitting the Developer ID archive to Apple.'
run_xcode notarization.log -exportArchive -archivePath "$archive" -exportPath "$output/submission" \
  -exportOptionsPlist "$output/upload.plist" -allowProvisioningUpdates
run_xcode export.log -exportArchive -archivePath "$archive" -exportPath "$output/export" \
  -exportOptionsPlist "$output/export.plist" -allowProvisioningUpdates

app="$output/export/FTPMount.app"
print 'Waiting for the Apple notarization ticket.'
for attempt in {1..30}; do
  if xcrun stapler staple "$app" > "$output/stapler.log" 2>&1; then break; fi
  if (( attempt == 30 )) || ! grep -Eq 'Error 65|Record not found|Could not find base64 encoded ticket' "$output/stapler.log"; then
    cat "$output/stapler.log" >&2
    fail "Could not staple $version. See $output/notarization.log"
  fi
  sleep 10
done

verify_app() {
  local bundle_path=$1 component plist signature
  codesign --verify --deep --strict "$bundle_path"
  for component in "$bundle_path" "$bundle_path/Contents/PlugIns/FTPMountProvider.appex" \
    "$bundle_path/Contents/Helpers/FTPMountAskPass"; do
    signature=$(codesign -dvv "$component" 2>&1)
    grep -q '^Authority=Developer ID Application:' <<< "$signature" || fail "Expected Developer ID signing for $component."
    grep -q 'flags=.*runtime' <<< "$signature" || fail "Expected hardened runtime for $component."
  done
  for plist in "$bundle_path/Contents/Info.plist" "$bundle_path/Contents/PlugIns/FTPMountProvider.appex/Contents/Info.plist"; do
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")" == "$bundle_version" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")" == "$build_number" ]]
  done
  scripts/test-platform.sh "$bundle_path"
  xcrun stapler validate "$bundle_path"
  /usr/sbin/spctl --assess --type execute --verbose=2 "$bundle_path"
}

ditto -c -k --sequesterRsrc --keepParent "$app" "$output/$asset"
(cd "$output" && shasum -a 256 "$asset" > "$asset.sha256")
mkdir "$output/unpacked"
ditto -x -k "$output/$asset" "$output/unpacked"
verify_app "$output/unpacked/FTPMount.app"
print -r -- "Verified package: $output/$asset"

if $publish; then
  git push origin "${commit}:refs/tags/$version"
  if [[ ${draft:-} != true ]]; then
    notes_args=(--generate-notes)
    if [[ -n "$notes_file" ]]; then notes_args=(--notes-file "$notes_file"); fi
    gh release create "$version" --repo "$github_repo" --verify-tag --draft --title "$version" "${notes_args[@]}"
  fi
  gh release upload "$version" --repo "$github_repo" --clobber "$output/$asset" "$output/$asset.sha256"
  for name in "$asset" "$asset.sha256"; do
    expected=$(shasum -a 256 "$output/$name" | cut -d ' ' -f 1)
    actual=$(gh release view "$version" --repo "$github_repo" --json assets \
      --jq ".assets[] | select(.name == \"$name\" and .state == \"uploaded\") | .digest")
    [[ "$actual" == "sha256:$expected" ]] || fail "GitHub digest does not match $name."
  done
  gh release edit "$version" --repo "$github_repo" --draft=false --latest
fi
