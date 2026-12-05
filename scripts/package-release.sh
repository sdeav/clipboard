#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd -P)"
output_root="${1:-"$project_dir/dist"}"
mkdir -p "$output_root"
output_root="$(cd "$output_root" && pwd -P)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/clipboard-release.XXXXXX")"
build_log="$work_dir/xcodebuild.log"

package_options=(-onlyUsePackageVersionsFromResolvedFile)
if [[ -n "${CLIPBOARD_SWIFT_PACKAGES_DIR:-}" ]]; then
  package_options+=(-clonedSourcePackagesDirPath "$CLIPBOARD_SWIFT_PACKAGES_DIR")
fi

printf 'Build log: %s\n' "$build_log"
if ! xcodebuild -project "$project_dir/Clipboard.xcodeproj" -scheme Clipboard \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath "$work_dir/DerivedData" "${package_options[@]}" \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- build > "$build_log" 2>&1; then
  tail -n 60 "$build_log" >&2
  exit 1
fi

app="$work_dir/DerivedData/Build/Products/Release/Clipboard.app"
worker="$app/Contents/XPCServices/ClipboardImageWorker.xpc"
app_info="$app/Contents/Info.plist"
worker_info="$worker/Contents/Info.plist"

plist_value() {
  plutil -extract "$2" raw -o - "$1"
}

version="$(plist_value "$app_info" CFBundleShortVersionString)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
[[ "$(plist_value "$app_info" CFBundleIdentifier)" == com.sdeav.Clipboard ]]
[[ "$(plist_value "$worker_info" CFBundleIdentifier)" == com.sdeav.Clipboard.ImageWorker ]]
[[ "$(plist_value "$worker_info" CFBundleShortVersionString)" == "$version" ]]
[[ "$(plist_value "$app_info" LSMinimumSystemVersion)" == 14.0 ]]
[[ "$(plist_value "$app_info" CFBundleVersion)" == "$(plist_value "$worker_info" CFBundleVersion)" ]]

verify_bundle() {
  local bundle="$1"
  local info="$bundle/Contents/Info.plist"
  local executable="$bundle/Contents/MacOS/$(plist_value "$info" CFBundleExecutable)"
  local expected_entitlements="$2"
  local actual_entitlements="$work_dir/$(basename "$bundle").entitlements"
  local signature

  lipo -verify_arch arm64 "$executable"
  lipo -verify_arch x86_64 "$executable"
  codesign --verify --strict "$bundle"
  signature="$(codesign -d --verbose=4 "$bundle" 2>&1)"
  [[ "$signature" == *'Signature=adhoc'* && "$signature" == *'TeamIdentifier=not set'* ]]
  codesign -d --xml --entitlements - "$bundle" > "$actual_entitlements"
  diff -u <(plutil -convert xml1 -o - "$expected_entitlements") \
    <(plutil -convert xml1 -o - "$actual_entitlements")
}

verify_bundle "$app" "$project_dir/Clipboard/Clipboard.entitlements"
verify_bundle "$worker" "$project_dir/ClipboardImageWorker/ClipboardImageWorker.entitlements"
codesign --verify --deep --strict "$app"
cmp "$project_dir/LICENSE" "$app/Contents/Resources/LICENSE"
diff -rq "$project_dir/ThirdPartyLicenses" "$app/Contents/Resources/ThirdPartyLicenses"

stage="$work_dir/disk-image"
mkdir "$stage"
ditto "$app" "$stage/Clipboard.app"
ln -s /Applications "$stage/Applications"

dmg="Clipboard-$version.dmg"
hdiutil create -volname Clipboard -srcfolder "$stage" -fs HFS+ -format UDZO "$work_dir/$dmg"
hdiutil verify "$work_dir/$dmg"
(
  cd "$work_dir"
  shasum -a 256 "$dmg" > "$dmg.sha256"
  shasum -a 256 -c "$dmg.sha256"
)

release_dir="$output_root/$version"
mkdir "$release_dir"
ditto "$app" "$release_dir/Clipboard.app"
cp "$work_dir/$dmg" "$work_dir/$dmg.sha256" "$release_dir/"
printf 'Release artifacts: %s\n' "$release_dir"
