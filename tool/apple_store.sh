#!/usr/bin/env bash
# Build and optionally upload one App Store Connect package on a GitHub macOS runner.
set -euo pipefail

platform="${1:-}"
case "$platform" in
  ios)
    destination='generic/platform=iOS'
    profile_extension=mobileprovision
    profile_secret=APPLE_IOS_PROFILE_BASE64
    signing_config=ios/Flutter/Signing.xcconfig
    package_name=Runner.ipa
    ;;
  macos)
    destination='generic/platform=macOS'
    profile_extension=provisionprofile
    profile_secret=APPLE_MACOS_PROFILE_BASE64
    signing_config=macos/Runner/Configs/Signing.xcconfig
    package_name=dynamite_app.pkg
    ;;
  *)
    echo 'Usage: tool/apple_store.sh {ios|macos}' >&2
    exit 2
    ;;
esac

require_environment() {
  local name
  for name in "$@"; do
    if [[ -z "${!name:-}" ]]; then
      echo "Required environment variable is empty: $name" >&2
      exit 1
    fi
  done
}

require_environment \
  RUNNER_TEMP GITHUB_OUTPUT APPLE_TEAM_ID APPLE_DIST_P12_BASE64 \
  APPLE_P12_PASSWORD "$profile_secret" FLUTTER_BUILD_NAME FLUTTER_BUILD_NUMBER \
  APPLE_UPLOAD
if [[ "$platform" == macos ]]; then
  require_environment APPLE_MAC_INSTALLER_P12_BASE64
fi
if [[ "$APPLE_UPLOAD" != true && "$APPLE_UPLOAD" != false ]]; then
  echo 'APPLE_UPLOAD must be exactly true or false' >&2
  exit 1
fi

work_dir="$(mktemp -d "$RUNNER_TEMP/apple-store.XXXXXX")"
keychain="$work_dir/signing.keychain-db"
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  rm -rf "$work_dir"
}
trap cleanup EXIT

keychain_password="$(openssl rand -base64 32)"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security list-keychains -d user -s "$keychain" $(security list-keychains -d user | tr -d '"')
security default-keychain -s "$keychain"

printf '%s' "$APPLE_DIST_P12_BASE64" | openssl base64 -d -A -out "$work_dir/distribution.p12"
security import "$work_dir/distribution.p12" -k "$keychain" -P "$APPLE_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/productbuild -T /usr/bin/productsign
if [[ "$platform" == macos ]]; then
  printf '%s' "$APPLE_MAC_INSTALLER_P12_BASE64" | openssl base64 -d -A -out "$work_dir/installer.p12"
  security import "$work_dir/installer.p12" -k "$keychain" -P "$APPLE_P12_PASSWORD" \
    -T /usr/bin/productbuild -T /usr/bin/productsign
fi
# Without an ACL granting headless access, codesign waits for a GUI keychain prompt.
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain"

printf '%s' "${!profile_secret}" | openssl base64 -d -A -out "$work_dir/profile.$profile_extension"
security cms -D -i "$work_dir/profile.$profile_extension" -o "$work_dir/profile.plist"
profile_uuid="$(/usr/libexec/PlistBuddy -c 'Print :UUID' "$work_dir/profile.plist")"
for profile_dir in \
  "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles" \
  "$HOME/Library/MobileDevice/Provisioning Profiles"; do
  mkdir -p "$profile_dir"
  cp "$work_dir/profile.$profile_extension" "$profile_dir/$profile_uuid.$profile_extension"
done

# Keep profile selection on Runner. A global xcodebuild override also reaches
# SwiftPM resource-bundle targets, which cannot use application profiles.
cat > "$signing_config" <<EOF
DEVELOPMENT_TEAM = $APPLE_TEAM_ID
CODE_SIGN_STYLE = Manual
CODE_SIGN_IDENTITY = Apple Distribution
PROVISIONING_PROFILE_SPECIFIER = $profile_uuid
EOF
if [[ "$platform" == ios ]]; then
  # The project-level SDK-specific identity otherwise overrides the xcconfig.
  echo 'CODE_SIGN_IDENTITY[sdk=iphoneos*] = Apple Distribution' >> "$signing_config"
fi

export_options="$work_dir/ExportOptions.plist"
cat > "$export_options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>export</string>
  <key>teamID</key>
  <string>$APPLE_TEAM_ID</string>
  <key>signingStyle</key>
  <string>manual</string>
  <key>signingCertificate</key>
  <string>Apple Distribution</string>
  <key>provisioningProfiles</key>
  <dict>
    <key>com.k3engineering.dynamite-sampler-app</key>
    <string>$profile_uuid</string>
  </dict>
  <key>uploadSymbols</key>
  <true/>
  <key>manageAppVersionAndBuildNumber</key>
  <false/>
</dict>
</plist>
EOF
if [[ "$platform" == macos ]]; then
  /usr/libexec/PlistBuddy -c 'Add :installerSigningCertificate string 3rd Party Mac Developer Installer' "$export_options"
fi

flutter build "$platform" --release --config-only \
  --build-name="$FLUTTER_BUILD_NAME" --build-number="$FLUTTER_BUILD_NUMBER"
store_dir="build/$platform/apple_store"
archive="$store_dir/Runner.xcarchive"
export_dir="$store_dir/export"
xcodebuild archive \
  -workspace "$platform/Runner.xcworkspace" \
  -scheme Runner \
  -configuration Release \
  -destination "$destination" \
  -archivePath "$archive"
xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportOptionsPlist "$export_options" \
  -exportPath "$export_dir"

package="$export_dir/$package_name"
test -f "$package"
dsyms="$store_dir/dSYMs.zip"
ditto -c -k --keepParent "$archive/dSYMs" "$dsyms"
printf 'package=%s\ndsyms=%s\n' "$package" "$dsyms" >> "$GITHUB_OUTPUT"

if [[ "$APPLE_UPLOAD" == true ]]; then
  require_environment ASC_APP_ID ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_P8_BASE64
  mkdir "$work_dir/private_keys"
  printf '%s' "$ASC_KEY_P8_BASE64" | openssl base64 -d -A \
    -out "$work_dir/private_keys/AuthKey_$ASC_KEY_ID.p8"
  chmod 600 "$work_dir/private_keys/AuthKey_$ASC_KEY_ID.p8"
  API_PRIVATE_KEYS_DIR="$work_dir/private_keys" xcrun altool \
    --upload-package "$package" \
    -t "$platform" \
    --apple-id "$ASC_APP_ID" \
    --bundle-id com.k3engineering.dynamite-sampler-app \
    --bundle-short-version-string "$FLUTTER_BUILD_NAME" \
    --bundle-version "$FLUTTER_BUILD_NUMBER" \
    --api-key "$ASC_KEY_ID" \
    --api-issuer "$ASC_ISSUER_ID"
fi
