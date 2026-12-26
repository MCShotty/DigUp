#!/bin/bash
# Builds DigUp for release: signed with a Developer ID and the hardened runtime, notarized and stapled, in a DMG.
#   SIGN_ID="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=DigUp scripts/release.sh
# NOTARY_PROFILE names notarytool credentials in your keychain, saved once with
#   xcrun notarytool store-credentials DigUp --apple-id you@example.com --team-id TEAMID
# (it asks for an app-specific password from appleid.apple.com). Output: build.noindex/release/DigUp-<version>.dmg
# With APPCAST=<path to appcast.xml> (and NOTES=<an HTML fragment> for the update window), the DMG is also signed for
# Sparkle and listed first in that update feed (scripts/appcast.py). Publishing the DMG and the feed is a separate step.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${SIGN_ID:?set SIGN_ID to a Developer ID Application identity (security find-identity -v -p codesigning)}"
: "${NOTARY_PROFILE:?set NOTARY_PROFILE to a notarytool keychain profile (see the top of this script)}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
APP=build.noindex/DigUp.app
OUT=build.noindex/release
# With APPCAST set the DMG gets signed for Sparkle at the end: make sure the key is in the keychain before the minutes of
# building and notarizing (sign_update -p prints the public key, or fails without one).
if [[ -n "${APPCAST:-}" ]]; then
  SIGN_UPDATE=.build/artifacts/sparkle/Sparkle/bin/sign_update
  if [[ -x "$SIGN_UPDATE" ]] && ! "$SIGN_UPDATE" -p >/dev/null 2>&1; then
    echo "APPCAST is set but sign_update finds no Sparkle key in the keychain: not building a DMG that can't be signed" >&2
    exit 1
  fi
fi
STAGE=""
cleanup() {
  if [[ -n "$STAGE" ]]; then
    rm -rf "$STAGE"
  fi
}
trap cleanup EXIT

notarize() {
  local target="$1"
  local result parsed status sub_id
  result=$(xcrun notarytool submit "$target" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)
  echo "$result"
  parsed=$(python3 -c '
import json, sys
data = json.loads(sys.argv[1])
print(data.get("status") or "")
print(data.get("id") or "")
' "$result")
  {
    IFS= read -r status || true
    IFS= read -r sub_id || true
  } <<< "$parsed"
  if [[ "$status" != "Accepted" ]]; then
    echo "notarization failed for $target (status=${status:-unknown}, id=${sub_id:-unknown})" >&2
    if [[ -n "${sub_id:-}" ]]; then
      xcrun notarytool log "$sub_id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    fi
    exit 1
  fi
}

rm -rf "$OUT"
mkdir -p "$OUT"

RELEASE=1 ./build.sh
codesign --verify --strict --deep --verbose=2 "$APP"

# The app itself is notarized and stapled first, so a copy dragged out of the DMG passes Gatekeeper offline too.
ditto -c -k --keepParent "$APP" "$OUT/DigUp.zip"
notarize "$OUT/DigUp.zip"
xcrun stapler staple "$APP"
rm -f "$OUT/DigUp.zip"

# The DMG: the app beside a link to /Applications. Signed, notarized and stapled as well.
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/DigUp.app"
ln -s /Applications "$STAGE/Applications"
DMG="$OUT/DigUp-$VERSION.dmg"
hdiutil create -quiet -volname "DigUp" -srcfolder "$STAGE" -fs HFS+ -format ULFO -ov "$DMG"
rm -rf "$STAGE"
STAGE=""
codesign --force --sign "$SIGN_ID" --timestamp "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
if [[ -n "${APPCAST:-}" ]]; then
  scripts/appcast.py "$DMG" "$APPCAST" ${NOTES:+--notes "$NOTES"}
fi
echo "Released $DMG ($(du -h "$DMG" | cut -f1))"
