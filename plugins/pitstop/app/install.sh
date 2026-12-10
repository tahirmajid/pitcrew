#!/bin/sh
set -eu
app_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
source_app="$app_dir/build/Build/Products/Release/Pitstop.app"
destination="$HOME/Applications/Pitstop.app"
if [ ! -d "$source_app" ]; then
    printf '%s\n' 'Run build.sh before installing Pitstop.' >&2
    exit 1
fi
mkdir -p "$HOME/Applications"
ditto "$source_app" "$destination"
open "$destination"
