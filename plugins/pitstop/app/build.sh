#!/bin/sh
set -eu
app_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
exec xcodebuild -project "$app_dir/Pitstop.xcodeproj" -scheme Pitstop \
    -configuration Release -destination "platform=macOS,arch=$(uname -m)" \
    -derivedDataPath "$app_dir/build" CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
