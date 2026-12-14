#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
work=$(mktemp -d /private/tmp/aiusagebar-check.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
export PYTHONDONTWRITEBYTECODE=1
python3 -B tests/privacy.py
PYTHONPATH="$PWD/src" python3 -B -m unittest discover -s tests
for file in menubar/Info.plist launchd/*.plist.example; do plutil -lint "$file"; done
python3 -B - <<'PY'
from pathlib import Path
from xml.etree import ElementTree
for file in Path(".").rglob("*.svg"):
    assert ElementTree.parse(file).getroot().tag == "{http://www.w3.org/2000/svg}svg"
PY
swiftc -D PANEL_PREVIEW -target "$(uname -m)-apple-macosx13.0" \
    menubar/*.swift tests/swift/*.swift -o "$work/native-tests"
"$work/native-tests"
AIUSAGE_BUILD_DIR="$work" bash menubar/build.sh
app="$work/AIUsageBar.app"
resources="$app/Contents/Resources"
plutil -lint "$app/Contents/Info.plist"
test "$(plutil -extract LSMinimumSystemVersion raw "$app/Contents/Info.plist")" = 13.0
xcrun vtool -show-build "$app/Contents/MacOS/AIUsageBar" | grep -E 'minos 13\.0$'
codesign -dv --verbose=4 "$app" 2>&1 | grep -E '^Signature=adhoc$'
test "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" = com.aiusagebar.app
(
    cd "$resources"
    export HOME="$work/home"
    mkdir -p "$HOME"
    /usr/bin/python3 -E -s -B -m aiusage.cli poll | grep -Fx '{"accounts": []}'
    test "$(stat -f %Lp "$HOME/.config/aiusagebar")" = 700
    test "$(stat -f %Lp "$HOME/.config/aiusagebar/config.json")" = 600
)
codesign --verify --deep --strict --verbose=2 "$app"
python3 -B tests/privacy.py
