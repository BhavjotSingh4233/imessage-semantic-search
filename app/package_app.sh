#!/bin/bash
# Build MessageSearch and wrap it in a minimal .app bundle by hand.
#
# There is no .xcodeproj and no `xcodebuild` on this machine — only the Xcode
# Command Line Tools. Everything below uses swiftpm + plutil + codesign, all of
# which ship with CLT.
#
#   ./package_app.sh              # release build -> ./build/Message Search.app
#   ./package_app.sh debug        # debug build instead
set -euo pipefail

APP_NAME="Message Search"
EXEC_NAME="MessageSearch"
BUNDLE_ID="com.local.messagesearch"
VERSION="0.1.0"

CONFIG="${1:-release}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$HERE/.." && pwd)"     # the python project root, absolute
OUT="$HERE/build"
APP="$OUT/$APP_NAME.app"

echo "==> swift build -c $CONFIG"
cd "$HERE"
xcrun swift build -c "$CONFIG"
BIN="$(xcrun swift build -c "$CONFIG" --show-bin-path)/$EXEC_NAME"
[ -x "$BIN" ] || { echo "build produced no executable at $BIN" >&2; exit 1; }

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$EXEC_NAME"

# LSUIElement = true  -> menu-bar-only: no Dock icon, no app menu, no window chrome.
# MSProjectDirectory  -> absolute path to the python project; a packaged app's cwd is
#                        "/", so the app cannot find search_server.py by relative path.
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>                  <string>$APP_NAME</string>
    <key>CFBundleDisplayName</key>           <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>            <string>$EXEC_NAME</string>
    <key>CFBundleIdentifier</key>            <string>$BUNDLE_ID</string>
    <key>CFBundlePackageType</key>           <string>APPL</string>
    <key>CFBundleShortVersionString</key>    <string>$VERSION</string>
    <key>CFBundleVersion</key>               <string>$VERSION</string>
    <key>CFBundleInfoDictionaryVersion</key> <string>6.0</string>
    <key>LSMinimumSystemVersion</key>        <string>13.0</string>
    <key>LSUIElement</key>                   <true/>
    <key>NSHighResolutionCapable</key>       <true/>
    <key>NSSupportsAutomaticTermination</key><false/>
    <key>NSSupportsSuddenTermination</key>   <false/>
    <key>MSProjectDirectory</key>            <string>$PROJECT_DIR</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP/Contents/PkgInfo"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Ad-hoc signature. Not required to run, but it gives the bundle a stable code
# identity, which keeps macOS from re-prompting for things and silences Gatekeeper
# noise for a locally built app. Needs no Xcode signing UI and no certificate.
echo "==> codesign (ad-hoc)"
codesign --force --sign - --timestamp=none "$APP" 2>&1 | sed 's/^/    /' || \
    echo "    (ad-hoc signing failed; the app still runs)"

echo
echo "Built: $APP"
echo "Project dir baked into Info.plist: $PROJECT_DIR"
echo
echo "Run it:      open \"$APP\""
echo "Foreground:  \"$APP/Contents/MacOS/$EXEC_NAME\"     # logs to the terminal"
echo "Quit:        menu bar icon -> Quit Message Search"
