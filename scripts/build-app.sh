#!/bin/bash
# Build Tailgate.app into ./build and code-sign it.
#
# Environment:
#   CONFIG=release|debug          (default release)
#   ARCHS="arm64 x86_64"          (default: this Mac's arch; CI builds universal)
#   VERSION=1.2.3                 CFBundleShortVersionString (default from Info.plist)
#   BUILD_NUMBER=42               CFBundleVersion
#   BUNDLE_ID=com.example.tailgate  override CFBundleIdentifier
#   TAILGATE_SIGN_IDENTITY=...    codesign identity (default: first "Apple Development" identity, else ad-hoc)
#   HARDENED=1                    hardened runtime + secure timestamp (required for notarization)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
ARCHS="${ARCHS:-$(uname -m)}"
ARCH_FLAGS=()
for a in $ARCHS; do ARCH_FLAGS+=(--arch "$a"); done

swift build -c "$CONFIG" "${ARCH_FLAGS[@]}"
BIN="$(swift build -c "$CONFIG" "${ARCH_FLAGS[@]}" --show-bin-path)/Tailgate"

APP=build/Tailgate.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Tailgate"
mkdir -p "$APP/Contents/Helpers"
cp "$(dirname "$BIN")/TailgateTile" "$APP/Contents/Helpers/TailgateTile"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# SwiftPM records the deployment target (14.0) as the SDK the app was built with, and macOS then gives
# the app the pre-macOS 26 look. Record the SDK that was really used.
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
if [ -n "$SDK_VERSION" ]; then
  for exe in "$APP/Contents/MacOS/Tailgate" "$APP/Contents/Helpers/TailgateTile"; do
    for a in $(lipo -archs "$exe"); do
      xcrun vtool -arch "$a" -set-build-version macos 14.0 "$SDK_VERSION" -replace -output "$exe" "$exe"
    done
  done
fi
# Only plain values go into the property list (they are spliced into PlistBuddy commands).
set_plist() {
  case "$2" in *[!A-Za-z0-9.-]*|"") echo "error: bad value for $1: $2" >&2; exit 1 ;; esac
  /usr/libexec/PlistBuddy -c "Set :$1 $2" "$APP/Contents/Info.plist"
}
[ -n "${BUNDLE_ID:-}" ] && set_plist CFBundleIdentifier "$BUNDLE_ID"
[ -n "${VERSION:-}" ] && set_plist CFBundleShortVersionString "${VERSION#v}"
[ -n "${BUILD_NUMBER:-}" ] && set_plist CFBundleVersion "$BUILD_NUMBER"

IDENTITY="${TAILGATE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 'Apple Development' | sed -E 's/.*"(.*)"/\1/' || true)}"
if [ -z "$IDENTITY" ]; then
  echo "note: no signing identity found; ad-hoc signing (macOS permissions reset on every build)"
  IDENTITY="-"
fi
if [ "${HARDENED:-0}" = "1" ] && [ "$IDENTITY" != "-" ]; then
  SIGN=(--force --options runtime --timestamp --sign "$IDENTITY")
else
  SIGN=(--force --timestamp=none --sign "$IDENTITY")
fi
codesign "${SIGN[@]}" "$APP/Contents/Helpers/TailgateTile"   # nested code first
codesign "${SIGN[@]}" "$APP"
codesign --verify --strict "$APP"
echo "Built $APP ($(lipo -archs "$APP/Contents/MacOS/Tailgate"), signed: $IDENTITY)"
