#!/bin/zsh
# Checks the history store (old files, snippets, smart actions, OCR, backup, sync, merge, widget file) in a throwaway HOME.
# Your real history is never read. Run: tools/selftest.sh
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
sed -e 's/^@main$//' -e 's/@Published private(set) var items/@Published var items/' Sources/ClipboardHistory.swift > "$T/app.swift"
swiftc -parse-as-library -swift-version 5 -target "$(uname -m)-apple-macos14.0" "$T/app.swift" Sources/WidgetShared.swift tools/selftest.swift -o "$T/t"
mkdir "$T/home" "$T/widget"
SAVED=$(pbpaste 2>/dev/null || true)
set +e; HOME="$T/home" CFFIXED_USER_HOME="$T/home" CH_WIDGET_DIR="$T/widget" "$T/t"; code=$?; set -e
printf %s "$SAVED" | pbcopy
rm -rf "$T"
exit $code
