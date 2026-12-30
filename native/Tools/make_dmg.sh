#!/bin/sh
# Builds ZestMail.dmg to hand to other people.
#
#   Tools/make_dmg.sh [config]
#
# The config is an xcconfig with the OAuth clients of that build, Team.xcconfig by default. It has the keys of
# Local.xcconfig and stays out of git the same way. Its values override Local.xcconfig, so the build an owner
# runs every day is not touched.
#
# The app in the image is signed with the certificate the config names. With an Apple Development certificate
# macOS on another Mac refuses the first launch: the person opens it once from System Settings, Privacy &
# Security, Open Anyway.
set -eu

cd "$(dirname "$0")/.."
CONFIG="${1:-Team.xcconfig}"
OUT=".build-dmg"
ARCHIVE="$OUT/ZestMail.xcarchive"
APP="$ARCHIVE/Products/Applications/ZestMail.app"

[ -f "$CONFIG" ] || { echo "No $CONFIG: copy Local.xcconfig.example to it and fill it in." >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"
xcodegen generate >/dev/null

echo "Building the archive with $CONFIG..."
if ! xcodebuild archive -project ZestMail.xcodeproj -scheme ZestMail -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$ARCHIVE" -derivedDataPath "$OUT/DerivedData" \
    -xcconfig "$CONFIG" -allowProvisioningUpdates >"$OUT/archive.log" 2>&1; then
    grep -E 'error:' "$OUT/archive.log" >&2 || tail -20 "$OUT/archive.log" >&2
    exit 1
fi
codesign --verify --deep --strict "$APP"

VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")
DMG="$OUT/ZestMail-$VERSION.dmg"

# The image holds the app and a link to Applications to drag it onto.
STAGE="$OUT/stage"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/ZestMail.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "ZestMail $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$DMG"
rm -rf "$STAGE"

echo "$PWD/$DMG"
