#!/usr/bin/env bash
# Build Moshammer for TestFlight and the App Store. Runs on macOS with Xcode only
# (ADR 0028); the normal build is `xtool dev` on Linux.
#
#   Scripts/store-build.sh archive [<build number>]
#       Builds an unsigned archive: .build/store/Moshammer.xcarchive
#
#   Scripts/store-build.sh upload
#       Signs that archive for distribution and uploads it to App Store Connect.
#       Environment:
#         APPLE_TEAM_ID   the developer team's ID
#         ASC_KEY_ID      App Store Connect API key: key ID
#         ASC_ISSUER_ID   App Store Connect API key: issuer ID
#         ASC_KEY_PATH    absolute path of the key's .p8 file
#
# What `archive` does that an xtool build does not:
#   - compiles Support/AppIcon.png into an asset catalog (the store refuses loose icons);
#   - builds with Xcode, from the project xtool generates out of xtool.yml;
#   - sets the build number and the display name in the generated Info.plist.
#
# Written for the bash 3.2 that macOS ships.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${ROOT}/.build/store"
ARCHIVE="${OUT}/Moshammer.xcarchive"
# Names xtool derives from the product in xtool.yml.
PRODUCT="MoshammerApp"
TARGET="${PRODUCT}-App"
PROJECT="${ROOT}/xtool/.xtool-tmp/${PRODUCT}.xcodeproj"
GENERATED_PLIST="${ROOT}/xtool/.xtool-tmp/${PRODUCT}/Info.plist"

log() { echo "store-build: $*"; }
die() {
  echo "store-build: error: $*" >&2
  exit 1
}
need() {
  command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"
}
plist() {
  /usr/libexec/PlistBuddy -c "$1" "$2"
}

[[ "$(uname -s)" == "Darwin" ]] || die "this script needs macOS and Xcode; on Linux use 'xtool dev'"

# ---- archive ----------------------------------------------------------------

# The app icon as an asset catalog, compiled to .build/store/assets.
compile_icon() {
  local catalog="${OUT}/Assets.xcassets" compiled="${OUT}/assets"
  mkdir -p "${catalog}/AppIcon.appiconset" "${compiled}"
  cp "${ROOT}/Support/AppIcon.png" "${catalog}/AppIcon.appiconset/AppIcon.png"
  cat >"${catalog}/Contents.json" <<'EOF'
{ "info": { "author": "xcode", "version": 1 } }
EOF
  cat >"${catalog}/AppIcon.appiconset/Contents.json" <<'EOF'
{
  "images": [
    { "filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024" }
  ],
  "info": { "author": "xcode", "version": 1 }
}
EOF
  local target
  target="$(plist "Print :MinimumOSVersion" "${GENERATED_PLIST}")"
  xcrun actool "${catalog}" \
    --compile "${compiled}" \
    --platform iphoneos \
    --target-device iphone \
    --minimum-deployment-target "${target}" \
    --app-icon AppIcon \
    --output-partial-info-plist "${OUT}/assets-Info.plist" \
    --errors --warnings
  [[ -f "${compiled}/Assets.car" ]] || die "actool wrote no Assets.car"
}

# xtool.yml with the compiled icon files added to its resources. The original is put
# back when the script ends.
with_store_resources() {
  local config="${ROOT}/xtool.yml"
  # The appended lines are list items: they only land in `resources:` when that is the
  # last key of the file.
  local last_key
  last_key="$(grep -E '^[A-Za-z]' "${config}" | tail -n 1)"
  [[ "${last_key}" == "resources:" ]] ||
    die "xtool.yml must end with its 'resources:' list (last key is '${last_key}')"
  cp "${config}" "${OUT}/xtool.yml.orig"
  trap 'cp "${OUT}/xtool.yml.orig" "${ROOT}/xtool.yml"' EXIT
  local file
  for file in "${OUT}/assets"/*; do
    echo "  - .build/store/assets/$(basename "${file}")" >>"${config}"
  done
}

generate_project() {
  (cd "${ROOT}" && xtool dev generate-xcode-project)
  [[ -d "${PROJECT}" ]] || die "xtool wrote no project at ${PROJECT}"
  [[ -f "${GENERATED_PLIST}" ]] || die "xtool wrote no Info.plist at ${GENERATED_PLIST}"
}

archive() {
  local build_number="${1:-1}"
  [[ "${build_number}" =~ ^[0-9]+$ ]] || die "the build number must be a whole number, got '${build_number}'"
  need xtool
  need xcodebuild

  rm -rf "${OUT}"
  mkdir -p "${OUT}"

  "${ROOT}/Scripts/fetch-ghostty-vt.sh" --ios-only

  # Once to learn the deployment target for actool, then again with the icon files as
  # resources.
  generate_project
  compile_icon
  with_store_resources
  generate_project

  # xtool names the app after the product; the name under the icon comes from
  # Support/Info.plist.
  local display_name
  display_name="$(plist "Print :CFBundleDisplayName" "${ROOT}/Support/Info.plist")"
  plist "Set :CFBundleDisplayName ${display_name}" "${GENERATED_PLIST}"
  plist "Set :CFBundleName ${display_name}" "${GENERATED_PLIST}"
  plist "Set :CFBundleVersion ${build_number}" "${GENERATED_PLIST}"
  # The icon now comes from the asset catalog; actool wrote the keys that name it.
  plist "Delete :CFBundleIconFile" "${GENERATED_PLIST}" || true
  plist "Merge ${OUT}/assets-Info.plist" "${GENERATED_PLIST}"

  log "schemes of the generated project:"
  xcodebuild -list -project "${PROJECT}"

  # Unsigned: the distribution signature is made at upload, so building needs no
  # certificate and no secret.
  xcodebuild archive \
    -project "${PROJECT}" \
    -scheme "${TARGET}" \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "${ARCHIVE}" \
    -derivedDataPath "${OUT}/DerivedData" \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym \
    CODE_SIGNING_ALLOWED=NO

  check_archive "${build_number}"
}

# Fails when the archive is not what the store takes.
check_archive() {
  local build_number="$1"
  local app="${ARCHIVE}/Products/Applications/${TARGET}.app"
  [[ -d "${app}" ]] || die "no app in the archive at ${app}"
  local info="${app}/Info.plist"
  log "the archived app:"
  ls -la "${app}"
  plutil -p "${info}"

  [[ -f "${app}/Assets.car" ]] || die "the app has no Assets.car"
  [[ -f "${app}/PrivacyInfo.xcprivacy" ]] || die "the app has no privacy manifest"
  [[ -f "${app}/ThirdPartyNotices.txt" ]] || die "the app has no licence notices"
  [[ "$(plist "Print :CFBundleVersion" "${info}")" == "${build_number}" ]] ||
    die "the app does not carry build number ${build_number}"
  plist "Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName" "${info}" >/dev/null ||
    die "the app's Info.plist names no icon from the asset catalog"
  local executable
  executable="$(plist "Print :CFBundleExecutable" "${info}")"
  [[ "$(lipo -archs "${app}/${executable}")" == "arm64" ]] || die "the executable is not arm64 only"
  log "symbols in the archive:"
  ls "${ARCHIVE}/dSYMs"
  log "archive is ready: ${ARCHIVE}"
}

# ---- upload -----------------------------------------------------------------

upload() {
  need xcodebuild
  [[ -d "${ARCHIVE}" ]] || die "no archive at ${ARCHIVE}; run '$0 archive' first"
  local name
  for name in APPLE_TEAM_ID ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH; do
    [[ -n "${!name:-}" ]] || die "${name} is not set"
  done
  [[ "${ASC_KEY_PATH}" == /* ]] || die "ASC_KEY_PATH must be an absolute path"
  [[ -f "${ASC_KEY_PATH}" ]] || die "no key file at ASC_KEY_PATH"

  # Signing happens here: Xcode asks App Store Connect for the distribution
  # certificate and profile with the API key, signs, and uploads.
  local options="${OUT}/ExportOptions.plist"
  cat >"${options}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>teamID</key>
	<string>${APPLE_TEAM_ID}</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>manageAppVersionAndBuildNumber</key>
	<false/>
	<key>uploadSymbols</key>
	<true/>
</dict>
</plist>
EOF

  xcodebuild -exportArchive \
    -archivePath "${ARCHIVE}" \
    -exportOptionsPlist "${options}" \
    -exportPath "${OUT}/export" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "${ASC_KEY_PATH}" \
    -authenticationKeyID "${ASC_KEY_ID}" \
    -authenticationKeyIssuerID "${ASC_ISSUER_ID}"
  log "uploaded; the build shows up in App Store Connect once Apple has processed it"
}

# ---- main -------------------------------------------------------------------

case "${1:-}" in
  archive)
    shift
    archive "$@"
    ;;
  upload)
    upload
    ;;
  *)
    die "usage: $0 archive [<build number>] | upload"
    ;;
esac
