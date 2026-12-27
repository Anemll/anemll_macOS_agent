#!/usr/bin/env bash
set -euo pipefail

# Builds a thin (~10-12 MB) macOS DMG installer for AnemllAgentHost.app.
# Models are NEVER baked into the DMG; they are downloaded and SHA-256 verified
# on first run via the in-app Models & Setup window (ModelManager).
#
# Usage:
#   scripts/build-dmg.sh [--app build/CC/Build/Products/Release/AnemllAgentHost.app] \
#                        [--out build/AnemllAgentHost-0.5.2.dmg] \
#                        [--sign "Developer ID Application: ..."] \
#                        [--notarize --keychain-profile AC_PASSWORD]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_PATH="$ROOT_DIR/build/CC/Build/Products/Release/AnemllAgentHost.app"
OUT_DMG=""
SIGN_ID=""
DO_NOTARIZE=0
KEYCHAIN_PROFILE=""
FORGE_APP=""
if [[ -d "/Applications/AnemllForgeMac-0.2.6.app" ]]; then
  FORGE_APP="/Applications/AnemllForgeMac-0.2.6.app"
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP_PATH="$2"; shift 2 ;;
    --out) OUT_DMG="$2"; shift 2 ;;
    --sign) SIGN_ID="$2"; shift 2 ;;
    --embed-forge) FORGE_APP="$2"; shift 2 ;;
    --no-embed-forge) FORGE_APP=""; shift ;;
    --notarize) DO_NOTARIZE=1; shift ;;
    --keychain-profile) KEYCHAIN_PROFILE="$2"; shift 2 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ ! -d "$APP_PATH" ]]; then
  echo "App bundle not found at $APP_PATH. Build Release first." >&2
  exit 1
fi

VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist")"
BUILD="$(plutil -extract CFBundleVersion raw "$APP_PATH/Contents/Info.plist")"
if [[ -z "$OUT_DMG" ]]; then
  OUT_DMG="$ROOT_DIR/build/AnemllAgentHost-${VERSION}-b${BUILD}.dmg"
fi

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT

ditto "$APP_PATH" "$STAGING/AnemllAgentHost.app"
if [[ -n "$FORGE_APP" && -d "$FORGE_APP" ]]; then
  echo "Embedding $FORGE_APP into Contents/Helpers/AnemllForgeMac.app..."
  mkdir -p "$STAGING/AnemllAgentHost.app/Contents/Helpers"
  rm -rf "$STAGING/AnemllAgentHost.app/Contents/Helpers/AnemllForgeMac.app"
  ditto "$FORGE_APP" "$STAGING/AnemllAgentHost.app/Contents/Helpers/AnemllForgeMac.app"
fi
ln -s /Applications "$STAGING/Applications"

if [[ -n "$SIGN_ID" ]]; then
  ENTITLEMENTS="$ROOT_DIR/AnemllAgentHost/AnemllAgentHost-Release.entitlements"
  echo "Re-signing helpers and app bundle with ${SIGN_ID} (preserving audio-input entitlement)..."
  if [[ -d "$STAGING/AnemllAgentHost.app/Contents/Helpers" ]]; then
    for helper in "$STAGING/AnemllAgentHost.app/Contents/Helpers/"*; do
      [[ -e "$helper" ]] || continue
      if [[ -d "$helper" && "$helper" == *.app ]]; then
        codesign --force --deep --options runtime --timestamp --sign "$SIGN_ID" "$helper"
      else
        codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$helper"
      fi
    done
  fi
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_ID" "$STAGING/AnemllAgentHost.app"
  codesign --verify --deep --strict --verbose=2 "$STAGING/AnemllAgentHost.app"
  codesign -d --entitlements :- "$STAGING/AnemllAgentHost.app" 2>/dev/null | grep -q "com.apple.security.device.audio-input" || {
    echo "ERROR: Missing com.apple.security.device.audio-input entitlement!" >&2
    exit 1
  }
fi

mkdir -p "$(dirname "$OUT_DMG")"
rm -f "$OUT_DMG"
hdiutil create \
  -volname "ANEMLL Agent Host ${VERSION} (b${BUILD})" \
  -srcfolder "$STAGING" \
  -ov -format UDZO \
  "$OUT_DMG"

if [[ -n "$SIGN_ID" ]]; then
  codesign --force --timestamp --sign "$SIGN_ID" "$OUT_DMG"
fi

if [[ "$DO_NOTARIZE" -eq 1 ]]; then
  if [[ -z "$KEYCHAIN_PROFILE" ]]; then
    echo "--notarize requires --keychain-profile <profile>" >&2
    exit 2
  fi
  xcrun notarytool submit "$OUT_DMG" --keychain-profile "$KEYCHAIN_PROFILE" --wait
  xcrun stapler staple "$OUT_DMG"
  spctl -a -vv -t open --context context:primary-signature "$OUT_DMG"
fi

echo "Created thin DMG: $OUT_DMG ($(du -sh "$OUT_DMG" | awk '{print $1}'))"
