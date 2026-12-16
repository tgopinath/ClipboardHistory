#!/bin/zsh
# Builds "Clipboard History.app" and installs it to ~/Applications.
# With an "Apple Development" identity in the keychain (a free Apple ID is enough) the app also gets
# its desktop widget, which shares data through a team-prefixed App Group. SIGN_ID=- forces ad-hoc (no widget).
set -euo pipefail
cd "$(dirname "$0")"

if [[ -z "${SIGN_ID:-}" ]]; then
  SIGN_ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)
  SIGN_ID="${SIGN_ID:--}"
fi
TEAM=""; GROUP=""
if [[ "$SIGN_ID" != "-" ]]; then
  TEAM=$(security find-certificate -c "$SIGN_ID" -p | openssl x509 -noout -subject | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p')
  [[ -n "$TEAM" ]] && GROUP="$TEAM.com.gopinath.clipboardhistory"
fi
TARGET="$(uname -m)-apple-macos14.0"

APP="build/Clipboard History.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -parse-as-library -swift-version 5 \
  -target "$TARGET" \
  Sources/ClipboardHistory.swift Sources/WidgetShared.swift \
  -o "$APP/Contents/MacOS/ClipboardHistory"

if [[ ! -f Icon/AppIcon.icns ]]; then
  swift Icon/make_icon.swift Icon
  iconutil -c icns Icon/AppIcon.iconset -o Icon/AppIcon.icns
  rm -rf Icon/AppIcon.iconset
fi
cp Icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Clipboard History</string>
  <key>CFBundleDisplayName</key><string>Clipboard History</string>
  <key>CFBundleIdentifier</key><string>com.gopinath.clipboardhistory</string>
  <key>CFBundleExecutable</key><string>ClipboardHistory</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>AppGroupID</key><string>$GROUP</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>com.gopinath.clipboardhistory</string>
    <key>CFBundleURLSchemes</key><array><string>clipboardhistory</string></array>
  </dict></array>
</dict></plist>
PLIST

if [[ -n "$GROUP" ]]; then
  # Desktop widget: a sandboxed WidgetKit extension that reads widget.json from the shared group folder.
  WX="$APP/Contents/PlugIns/ClipboardHistoryWidget.appex"
  mkdir -p "$WX/Contents/MacOS"
  swiftc -O -parse-as-library -swift-version 5 -target "$TARGET" \
    Widget/ClipWidget.swift Sources/WidgetShared.swift \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -o "$WX/Contents/MacOS/ClipboardHistoryWidget"
  cat > "$WX/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>ClipboardHistoryWidget</string>
  <key>CFBundleDisplayName</key><string>Clipboard History</string>
  <key>CFBundleIdentifier</key><string>com.gopinath.clipboardhistory.widget</string>
  <key>CFBundleExecutable</key><string>ClipboardHistoryWidget</string>
  <key>CFBundlePackageType</key><string>XPC!</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>AppGroupID</key><string>$GROUP</string>
  <key>NSExtension</key><dict>
    <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
  </dict>
</dict></plist>
PLIST
  ENT=$(mktemp -d)
  cat > "$ENT/widget.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.app-sandbox</key><true/>
  <key>com.apple.security.application-groups</key><array><string>$GROUP</string></array>
</dict></plist>
PLIST
  cat > "$ENT/app.entitlements" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.application-groups</key><array><string>$GROUP</string></array>
</dict></plist>
PLIST
  codesign --force --sign "$SIGN_ID" --entitlements "$ENT/widget.entitlements" "$WX"
  codesign --force --sign "$SIGN_ID" --entitlements "$ENT/app.entitlements" "$APP"
  rm -rf "$ENT"
  codesign --verify --deep --strict "$APP"
  echo "Signed with $SIGN_ID (desktop widget included)"
else
  codesign --force --sign - "$APP"
  echo "Ad-hoc signed: no Apple Development identity, so no desktop widget"
fi

if [[ "${1:-}" == "--dmg" ]]; then
  STAGE=build/dmg
  mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "Clipboard History" -srcfolder "$STAGE" -ov -format UDZO "build/ClipboardHistory.dmg" >/dev/null
  rm -rf "$STAGE"
  echo "Created build/ClipboardHistory.dmg"
elif [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  pkill -x ClipboardHistory 2>/dev/null || true
  rm -rf ~/Applications/"Clipboard History.app"
  cp -R "$APP" ~/Applications/
  open ~/Applications/"Clipboard History.app"
  echo "Installed and launched ~/Applications/Clipboard History.app"
else
  echo "Built $APP  (./build.sh --install to install and launch, ./build.sh --dmg for a disk image)"
fi
