#!/bin/sh
# Copies the app icon from the design kit (design/zest-mail-v3/assets/app-icon, rendered there by
# tools/export_icon.sh from the vector) into the asset catalog.
#   native/Tools/make_icon.sh
set -eu
cd "$(dirname "$0")/.."
source=../design/zest-mail-v3/assets/app-icon
set=ZestMail/Assets.xcassets/AppIcon.appiconset
images=
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        pixels=$((size * scale))
        cp "$source/icon-$pixels.png" "$set/icon-$pixels.png"
        images="$images${images:+,}
    { \"idiom\" : \"mac\", \"size\" : \"${size}x${size}\", \"scale\" : \"${scale}x\", \"filename\" : \"icon-$pixels.png\" }"
    done
done
info='"info" : { "author" : "xcode", "version" : 1 }'
printf '{\n  "images" : [%s\n  ],\n  %s\n}\n' "$images" "$info" > "$set/Contents.json"
printf '{\n  %s\n}\n' "$info" > ZestMail/Assets.xcassets/Contents.json
