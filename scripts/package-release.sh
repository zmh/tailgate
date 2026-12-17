#!/bin/bash
# Notarize build/Tailgate.app and package it as a .dmg and .zip in ./dist.
#
# Notarization credentials (either set):
#   App Store Connect API key:  NOTARY_KEY_ID, NOTARY_ISSUER_ID, NOTARY_KEY (contents of the .p8). Preferred.
#   Apple ID:                   APPLE_ID, APPLE_TEAM_ID, APPLE_APP_PASSWORD (app-specific password).
#                               notarytool takes this password as an argument, so other processes on
#                               the machine can see it while it runs.
# Without credentials the artifacts are produced but not notarized.
#   TAILGATE_SIGN_IDENTITY      identity used to sign the .dmg
#   VERSION                     used in file names (default from the app's Info.plist)
set -euo pipefail
cd "$(dirname "$0")/.."

APP=build/Tailgate.app
[ -d "$APP" ] || { echo "build/Tailgate.app not found; run scripts/build-app.sh first"; exit 1; }
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")}"
VERSION="${VERSION#v}"
DIST=dist
rm -rf "$DIST"; mkdir -p "$DIST"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

NOTARY_ARGS=()
if [ -n "${NOTARY_KEY_ID:-}" ] && [ -n "${NOTARY_ISSUER_ID:-}" ] && [ -n "${NOTARY_KEY:-}" ]; then
  (umask 077; printf '%s' "$NOTARY_KEY" > "$WORK/AuthKey.p8")
  NOTARY_ARGS=(--key "$WORK/AuthKey.p8" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_PASSWORD:-}" ]; then
  NOTARY_ARGS=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_APP_PASSWORD")
fi

notarize() {
  local file="$1"
  if [ ${#NOTARY_ARGS[@]} -eq 0 ]; then
    echo "warning: no notarization credentials; skipping notarization of $(basename "$file")"
    return 0
  fi
  echo "Notarizing $(basename "$file")…"
  local out
  out="$(xcrun notarytool submit "$file" "${NOTARY_ARGS[@]}" --wait --output-format json)"
  echo "$out"
  local status id
  status="$(echo "$out" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))')"
  if [ "$status" != "Accepted" ]; then
    id="$(echo "$out" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))')"
    [ -n "$id" ] && xcrun notarytool log "$id" "${NOTARY_ARGS[@]}" || true
    echo "error: notarization failed ($status)"
    exit 1
  fi
}

# 1. Notarize and staple the app itself.
ditto -c -k --keepParent "$APP" "$WORK/Tailgate.zip"
notarize "$WORK/Tailgate.zip"
[ ${#NOTARY_ARGS[@]} -gt 0 ] && xcrun stapler staple "$APP"

# 2. Zip of the stapled app.
ditto -c -k --keepParent "$APP" "$DIST/Tailgate-$VERSION.zip"

# 3. Drag-to-Applications disk image.
mkdir "$WORK/dmg"
cp -R "$APP" "$WORK/dmg/"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -volname "Tailgate" -srcfolder "$WORK/dmg" -ov -format UDZO "$DIST/Tailgate-$VERSION.dmg" >/dev/null
if [ -n "${TAILGATE_SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$TAILGATE_SIGN_IDENTITY" "$DIST/Tailgate-$VERSION.dmg"
fi
notarize "$DIST/Tailgate-$VERSION.dmg"
[ ${#NOTARY_ARGS[@]} -gt 0 ] && xcrun stapler staple "$DIST/Tailgate-$VERSION.dmg"

# The same image under a name that doesn't change, so one link always fetches the newest release:
#   https://github.com/<owner>/<repo>/releases/latest/download/Tailgate.dmg
cp "$DIST/Tailgate-$VERSION.dmg" "$DIST/Tailgate.dmg"

(cd "$DIST" && shasum -a 256 Tailgate* > SHA256SUMS.txt)
ls -lh "$DIST"
