#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="GlucyScope"
BUNDLE="$APP_NAME.app"
BUILD_TAG="$(date +"%Y%m%d.%H%M")"
INSTALL=0
if [ "${1:-}" = "--install" ]; then INSTALL=1; fi

# Code signing: WidgetKit registration silently ignores ad-hoc signatures.
# With no identity we fall back to ad-hoc (app runs fine, widgets won't
# register). Provide one via env or a free "Apple Development" certificate
# (Xcode → Settings → Accounts → Apple ID → Manage Certificates → +):
#   CODESIGN_IDENTITY="Apple Development: you@example.com (TEAMID)" ./build_app.sh --install
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$CODESIGN_IDENTITY" ]; then
    CODESIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 -oE '"Apple Development[^"]*"' | tr -d '"' || true)"
fi
if [ -z "$CODESIGN_IDENTITY" ]; then
    echo "==> No signing identity — ad-hoc signing (widgets will NOT register)."
    CODESIGN_IDENTITY="-"
else
    echo "==> Signing with identity: $CODESIGN_IDENTITY"
fi

echo "==> Building $APP_NAME (release)..."
swift build -c release
# Products may live under .build/out (custom scratch layout) — ask SwiftPM.
BIN_DIR="$(swift build -c release --show-bin-path)"
BINARY="$BIN_DIR/$APP_NAME"

echo "==> Assembling bundle $BUNDLE (build $BUILD_TAG)..."
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
cp "$BINARY" "$BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$BUNDLE/Contents/MacOS/$APP_NAME"

cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>GlucyScope</string>
    <key>CFBundleDisplayName</key><string>GlucyScope</string>
    <key>CFBundleIdentifier</key><string>com.glucyscope.app</string>
    <key>CFBundleVersion</key><string>$BUILD_TAG</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>GlucyScope</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key><true/>
        <key>NSAllowsArbitraryLoads</key><true/>
    </dict>
    <key>NSUserNotificationAlertStyle</key><string>alert</string>
</dict>
</plist>
PLIST

echo "==> Codesigning ($CODESIGN_IDENTITY)..."
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$BUNDLE"

echo "==> Building widgets (GlucyScopeWidgets.appex)..."
WIDGET_BUNDLE="$BUNDLE/Contents/PlugIns/GlucyScopeWidgets.appex"
mkdir -p "$WIDGET_BUNDLE/Contents/MacOS"
SDK_PATH="$(xcrun --show-sdk-path)"
# Shared models compile straight into the extension (no new persistence,
# no preferences access — it only renders widget_state.json).
# shellcheck disable=SC2086
swiftc -sdk "$SDK_PATH" -target arm64-apple-macosx14.0 -O \
    Sources/GlucyScope/Models/GlucoseEntry.swift \
    Sources/GlucyScope/Models/TrendEngine.swift \
    Sources/GlucyScope/Models/GlucoseStats.swift \
    Sources/GlucyScope/Models/Downsampler.swift \
    Sources/GlucyScope/Models/AppConfiguration.swift \
    Sources/GlucyScope/Models/GlanceSnapshot.swift \
    Sources/GlucyScope/Views/Theme.swift \
    Sources/GlucyScopeWidgets/GlucyScopeWidgets.swift \
    -framework SwiftUI -framework WidgetKit -framework AppKit \
    -Xlinker -bundle \
    -o "$WIDGET_BUNDLE/Contents/MacOS/GlucyScopeWidgets"

cat > "$WIDGET_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>GlucyScopeWidgets</string>
    <key>CFBundleDisplayName</key><string>GlucyScopeWidgets</string>
    <key>CFBundleIdentifier</key><string>com.glucyscope.app.widgets</string>
    <key>CFBundleVersion</key><string>$BUILD_TAG</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
    <key>CFBundleExecutable</key><string>GlucyScopeWidgets</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
PLIST

echo "==> Re-signing with widgets embedded..."
codesign --force --deep --sign "$CODESIGN_IDENTITY" "$BUNDLE"
codesign --verify --deep --strict "$BUNDLE" && echo "codesign OK"
file "$WIDGET_BUNDLE/Contents/MacOS/GlucyScopeWidgets" | grep -q "bundle" && echo "appex bundle OK"

if [ "$INSTALL" = "1" ]; then
    echo "==> Installing to /Applications (canonical location for widget discovery)..."
    rm -rf /Applications/GlucyScope.app
    cp -R "$BUNDLE" /Applications/GlucyScope.app
    LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    "$LSREG" -f /Applications/GlucyScope.app
    pluginkit -a /Applications/GlucyScope.app/Contents/PlugIns/GlucyScopeWidgets.appex || true
    sleep 2
    if pluginkit -m 2>/dev/null | grep -qi glucy; then
        echo "widget registered OK"
    else
        echo "NOTE: extension not yet in pluginkit DB (re-run after restart if missing)"
    fi
    echo "==> Refreshing widget gallery (no relogin)..."
    killall notificationcenter 2>/dev/null || true
    killall Wallpaper 2>/dev/null || true
fi

echo "==> Done: $BUNDLE"
echo "    Launch with: open $BUNDLE"
echo "    Widgets: right-click Desktop > Edit Widgets > GlucyScope (use --install for system install + registration)"
