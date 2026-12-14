#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
dest="${AIUSAGE_BUILD_DIR:-$HOME/Applications}"
mkdir -p "$dest"
work=$(mktemp -d "$dest/.aiusagebar.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/AIUsageBar.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources/icons" "$resources/aiusage"
swiftc -O -whole-module-optimization -target "$(uname -m)-apple-macosx13.0" \
    menubar/*.swift -o "$app/Contents/MacOS/AIUsageBar"
cp menubar/Info.plist "$app/Contents/"
cp menubar/icons/*.svg "$resources/icons/"
cp src/aiusage/*.py "$resources/aiusage/"
cp config.example.json "$resources/"
xattr -cr "$app"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
target="$dest/AIUsageBar.app"
if [[ -e "$target" || -L "$target" ]]; then
    if [[ -L "$target" || "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$target/Contents/Info.plist")" != com.aiusagebar.app ]]; then
        echo "Destination belongs to another app. Set AIUSAGE_BUILD_DIR." >&2
        exit 1
    fi
    mv "$target" "$work/previous.app"
fi
if ! mv "$app" "$target"; then
    if [[ -d "$work/previous.app" ]]; then mv "$work/previous.app" "$target"; fi
    exit 1
fi
echo "Built and verified $target"
