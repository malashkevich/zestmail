#!/bin/sh
# Builds ZestMail.dmg to hand to other people.
#
#   Tools/make_dmg.sh [config]
#
# The config is an xcconfig with the OAuth clients of that build, Team.xcconfig by default. It has the keys of
# Local.xcconfig and stays out of git the same way. Its values override Local.xcconfig, so the build an owner
# runs every day is not touched.
#
# With a Developer ID Application certificate of the config's team in the keychain, the app is signed with it,
# notarized by Apple through the account Xcode is signed in to, and opens on another Mac without questions.
# Without one the app keeps the signature of the config, and macOS on another Mac refuses the first launch:
# the person opens it once from System Settings, Privacy & Security, Open Anyway.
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

TEAM=$(sed -n 's/^DEVELOPMENT_TEAM *= *//p' "$CONFIG" | tail -1)
IDENTITY=$(security find-identity -v -p codesigning | sed -n "s/.*\"\(Developer ID Application: .*($TEAM)\)\"/\1/p" | head -1)

if [ -n "$TEAM" ] && [ -n "$IDENTITY" ]; then
    echo "Signing as $IDENTITY and sending to Apple..."
    cat >"$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>developer-id</string>
	<key>destination</key><string>upload</string>
	<key>teamID</key><string>$TEAM</string>
	<key>signingStyle</key><string>manual</string>
	<key>signingCertificate</key><string>Developer ID Application</string>
</dict>
</plist>
PLIST
    if ! xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OUT/ExportOptions.plist" \
        -exportPath "$OUT/export" -allowProvisioningUpdates >"$OUT/export.log" 2>&1; then
        grep -E 'error:' "$OUT/export.log" >&2 || tail -20 "$OUT/export.log" >&2
        exit 1
    fi
    # Apple answers in a minute or a few. The app comes back with the ticket stapled.
    TRIES=0
    until xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT/notarized" \
        >"$OUT/notarized.log" 2>&1; do
        TRIES=$((TRIES + 1))
        if [ "$TRIES" -ge 80 ]; then
            echo "Apple has not notarized the app in 20 minutes, see $OUT/notarized.log" >&2
            exit 1
        fi
        rm -rf "$OUT/notarized"
        sleep 15
    done
    APP="$OUT/notarized/ZestMail.app"
    xcrun stapler validate -q "$APP"
else
    IDENTITY=""
    echo "No Developer ID Application certificate for team ${TEAM:-(none)}: the image is not notarized."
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
[ -z "$IDENTITY" ] || codesign --sign "$IDENTITY" --timestamp "$DMG"

echo "$PWD/$DMG"
