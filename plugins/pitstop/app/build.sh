#!/bin/sh
set -eu
app_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
xcodebuild -project "$app_dir/Pitstop.xcodeproj" -scheme Pitstop \
    -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$app_dir/build" CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
# A stable local identity keeps the Accessibility grant across rebuilds; ad-hoc changes it every build.
hash=$(security find-identity -p codesigning | awk '/"Pitstop Local Signing"/ { print $2; exit }')
if [ -n "$hash" ]; then
    codesign --force --deep --sign "$hash" \
        -r="designated => identifier \"dev.tahirmajid.pitstop\" and certificate leaf = H\"$hash\"" \
        "$app_dir/build/Build/Products/Release/Pitstop.app"
fi
