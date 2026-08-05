#!/usr/bin/env bash
#
# Build Hearsay for macOS in Release and install it into /Applications.
#
# Everything it needs is in this repo: the Xcode project is regenerated first
# (it is gitignored), the build uses its own derived-data directory under
# build/ so it can't collide with Xcode's or with a verification build, and
# the app is replaced atomically rather than written over in place.
#
#   tools/install-macos.sh
#   HEARSAY_INSTALL_DIR=~/Applications tools/install-macos.sh
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

APP_NAME="hearsay.app"
DERIVED_DATA="${HEARSAY_DERIVED_DATA:-$REPO_ROOT/build/install-dd}"
INSTALL_DIR="${HEARSAY_INSTALL_DIR:-/Applications}"
TARGET="$INSTALL_DIR/$APP_NAME"

if command -v xcodegen >/dev/null 2>&1; then
  XCODEGEN="$(command -v xcodegen)"
elif [ -x /opt/homebrew/bin/xcodegen ]; then
  XCODEGEN=/opt/homebrew/bin/xcodegen
else
  echo "error: xcodegen not found. Install it with: brew install xcodegen" >&2
  exit 1
fi

echo "==> Generating Hearsay.xcodeproj"
"$XCODEGEN" generate

echo "==> Building Hearsay (Release) into $DERIVED_DATA"
xcodebuild \
  -project Hearsay.xcodeproj \
  -scheme Hearsay \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED_DATA" \
  build

APP_PATH="$DERIVED_DATA/Build/Products/Release/$APP_NAME"
if [ ! -d "$APP_PATH" ]; then
  APP_PATH="$(find "$DERIVED_DATA/Build/Products" -maxdepth 2 -name "$APP_NAME" -type d -print -quit || true)"
fi
if [ -z "${APP_PATH:-}" ] || [ ! -d "$APP_PATH" ]; then
  echo "error: the build succeeded but $APP_NAME wasn't where it should be." >&2
  echo "       looked under $DERIVED_DATA/Build/Products" >&2
  exit 1
fi

if [ ! -w "$INSTALL_DIR" ]; then
  echo "error: $INSTALL_DIR isn't writable. Re-run with sudo, or set" >&2
  echo "       HEARSAY_INSTALL_DIR=~/Applications" >&2
  exit 1
fi

# Replace, don't overwrite: a half-written bundle is worse than no bundle.
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/hearsay-install.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT

echo "==> Installing to $TARGET"
ditto "$APP_PATH" "$STAGING/$APP_NAME"
rm -rf "$TARGET"
mv "$STAGING/$APP_NAME" "$TARGET"

# The app used to install as Lullaby.app; leaving the old bundle beside the
# new one would mean two copies of the same app in /Applications.
LEGACY_APP_NAME="Lullaby.app"
if [ -d "$INSTALL_DIR/$LEGACY_APP_NAME" ]; then
  echo "==> Removing the old $INSTALL_DIR/$LEGACY_APP_NAME"
  rm -rf "${INSTALL_DIR:?}/$LEGACY_APP_NAME"
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist" 2>/dev/null || echo '?')"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$TARGET/Contents/Info.plist" 2>/dev/null || echo '?')"

echo
echo "Installed hearsay $VERSION ($BUILD) to $TARGET"
echo "Open it with:  open \"$TARGET\""
