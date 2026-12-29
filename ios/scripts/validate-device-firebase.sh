#!/bin/bash
# Screenshot and compile-only simulator builds can omit Firebase.
set -eu
if [[ "${PLATFORM_NAME:-}" != "iphoneos" && "${PLATFORM_NAME:-}" != "xros" ]]; then
  exit 0
fi

config="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/GoogleService-Info.plist"
fail() {
  echo "error: $1 Put the correct GoogleService-Info.plist in ios/LuminaLog/Resources and run xcodegen generate."
  exit 1
}

[[ -f "$config" ]] || fail "Firebase configuration is missing from the device app bundle."
/usr/bin/plutil -lint "$config" >/dev/null 2>&1 || fail "Bundled Firebase configuration is not a valid plist."

for key in GOOGLE_APP_ID API_KEY PROJECT_ID BUNDLE_ID; do
  value=$(/usr/libexec/PlistBuddy -c "Print :$key" "$config" 2>/dev/null) || fail "Bundled Firebase configuration is missing $key."
  [[ -n "$value" ]] || fail "Bundled Firebase configuration has an empty $key."
done

bundle_id=$(/usr/libexec/PlistBuddy -c "Print :BUNDLE_ID" "$config")
[[ "$bundle_id" == "$PRODUCT_BUNDLE_IDENTIFIER" ]] || fail "Bundled Firebase configuration belongs to a different app."
