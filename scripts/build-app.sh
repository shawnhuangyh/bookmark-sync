#!/bin/bash
# Builds a Release dist/Bookmark Sync.app with Xcode. Signing comes from BookmarkSync.xcodeproj; keeping
# the same identity keeps Full Disk Access across rebuilds. Extra arguments go to xcodebuild, for
# example `scripts/build-app.sh DEVELOPMENT_TEAM=XXXXXXXXXX`.
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=.build/xcode
xcodebuild -project BookmarkSync.xcodeproj -scheme BookmarkSync -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED" -quiet "$@" build
APP="dist/Bookmark Sync.app"
rm -rf "$APP"
mkdir -p dist
ditto "$DERIVED/Build/Products/Release/Bookmark Sync.app" "$APP"
codesign --verify --strict --deep "$APP"
echo "Built $APP"
