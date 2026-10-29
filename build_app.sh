#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="GlucyScope"
BUNDLE="$APP_NAME.app"
BUILD_TAG="$(date +"%Y%m%d.%H%M")"
INSTALL=0
if [ "${1:-}" = "--install" ]; then INSTALL=1; fi

# Code signing: WidgetKit registration silently ignores ad-hoc signatures.
# Provide one via env or a free "Apple Development" certificate
# (Xcode → Settings → Accounts → Apple ID → Manage Certificates → +):
#   CODESIGN_IDENTITY="Apple Development: you@example.com" ./build_app.sh --install
#
# NOTE: `security find-identity -v -p codesigning` only lists TRUSTED
# identities, so an untrusted (self-rooted) development certificate — the
# normal state for a locally created dev cert — shows up as "0 identities"
# even though codesign can use it. Detection therefore tries candidates.
# Signing probe with a watchdog: an identity whose private key is not yet
# allowed for codesign makes `codesign` wait on a keychain dialog forever.
probe_sign() {
    local identity="$1" file="$2"
    codesign -f -s "$identity" "$file" >/dev/null 2>&1 &
    local pid=$!
    for _ in $(seq 1 50); do
        if ! kill -0 "$pid" 2>/dev/null; then wait "$pid"; return $?; fi
        sleep 0.2
    done
    kill "$pid" 2>/dev/null
    return 1
}

IDENTITY_CACHE=".signing-identity"
detect_identity() {
    if [ -n "${CODESIGN_IDENTITY:-}" ]; then echo "$CODESIGN_IDENTITY"; return; fi
    local probe; probe="$(mktemp -t glucyscope_id).txt"
    echo probe > "$probe"
    local cand
    # 0) The identity that worked last time.
    if [ -f "$IDENTITY_CACHE" ]; then
        cand="$(cat "$IDENTITY_CACHE")"
        if [ -n "$cand" ] && probe_sign "$cand" "$probe"; then rm -f "$probe"; echo "$cand"; return; fi
    fi
    # 1) Valid identities, by SHA-1 (names can be ambiguous: renewing a dev
    #    cert leaves two identities with the identical common name).
    #    "0 valid" usually means the Apple WWDR G3 intermediate is missing:
    #    https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer
    while IFS= read -r cand; do
        [ -z "$cand" ] && continue
        if probe_sign "$cand" "$probe"; then
            rm -f "$probe"; echo "$cand" > "$IDENTITY_CACHE"; echo "$cand"; return
        fi
    done < <(security find-identity -v -p codesigning 2>/dev/null | grep -oE '[0-9A-F]{40}')
    rm -f "$probe"
    echo "-"
}

CODESIGN_IDENTITY="$(detect_identity)"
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
    <key>NSLocalNetworkUsageDescription</key><string>GlucyScope finds and connects to JugglucoNG on your local network to receive glucose readings.</string>
    <key>NSBonjourServices</key>
    <array><string>_jugglucong._tcp</string></array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>com.glucyscope.app</string>
            <key>CFBundleURLSchemes</key>
            <array><string>glucyscope</string></array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "==> Building widgets (GlucyScopeWidgets.appex)..."
WIDGET_BUNDLE="$BUNDLE/Contents/PlugIns/GlucyScopeWidgets.appex"
mkdir -p "$WIDGET_BUNDLE/Contents/MacOS"
SDK_PATH="$(xcrun --show-sdk-path)"
ARCH="$(uname -m)"
# Shared models compile straight into the extension (no new persistence,
# no preferences access — it only renders widget_state.json).
# The appex MUST be a Mach-O executable (LC_MAIN via @main WidgetBundle),
# not an MH_BUNDLE: ExtensionKit launches it as its own process.
# shellcheck disable=SC2086
swiftc -sdk "$SDK_PATH" -target "$ARCH-apple-macosx14.0" -O \
    -parse-as-library -application-extension \
    -module-name GlucyScopeWidgets \
    Sources/GlucyScope/Models/GlucoseEntry.swift \
    Sources/GlucyScope/Models/TrendEngine.swift \
    Sources/GlucyScope/Models/GlucoseStats.swift \
    Sources/GlucyScope/Models/Downsampler.swift \
    Sources/GlucyScope/Models/AppConfiguration.swift \
    Sources/GlucyScope/Models/GlanceSnapshot.swift \
    Sources/GlucyScope/Views/Theme.swift \
    Sources/GlucyScope/Views/Sparkline.swift \
    Sources/GlucyScopeWidgets/GlucyScopeWidgets.swift \
    -framework SwiftUI -framework WidgetKit -framework AppKit \
    -o "$WIDGET_BUNDLE/Contents/MacOS/GlucyScopeWidgets"

cat > "$WIDGET_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleName</key><string>GlucyScopeWidgets</string>
    <key>CFBundleDisplayName</key><string>GlucyScope</string>
    <key>CFBundleIdentifier</key><string>com.glucyscope.app.widgets</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleVersion</key><string>$BUILD_TAG</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
    <key>CFBundleExecutable</key><string>GlucyScopeWidgets</string>
    <key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
PLIST

# WidgetKit refuses unsandboxed extensions. The only file access the widget
# needs is read-only on the app's Application Support folder.
WIDGET_ENTITLEMENTS="$(mktemp -t glucyscope_widget).entitlements"
cat > "$WIDGET_ENTITLEMENTS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key><true/>
    <key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key>
    <array><string>/Library/Application Support/GlucyScope/</string></array>
</dict>
</plist>
PLIST

# Sign inside-out WITHOUT --deep: --deep re-signs nested code and silently
# drops the appex entitlements (no sandbox → extension never registers).
echo "==> Codesigning ($CODESIGN_IDENTITY)..."
codesign --force --sign "$CODESIGN_IDENTITY" --options runtime \
    --entitlements "$WIDGET_ENTITLEMENTS" "$WIDGET_BUNDLE"
codesign --force --sign "$CODESIGN_IDENTITY" --options runtime "$BUNDLE"
rm -f "$WIDGET_ENTITLEMENTS"
codesign --verify --deep --strict "$BUNDLE" && echo "codesign OK"
codesign -d --entitlements - "$WIDGET_BUNDLE" 2>/dev/null | grep -q app-sandbox && echo "appex sandboxed OK"
file "$WIDGET_BUNDLE/Contents/MacOS/GlucyScopeWidgets" | grep -q "executable" && echo "appex executable OK"

if [ "$INSTALL" = "1" ]; then
    echo "==> Installing to /Applications (canonical location for widget discovery)..."
    pkill -x GlucyScope 2>/dev/null || true
    rm -rf /Applications/GlucyScope.app
    cp -R "$BUNDLE" /Applications/GlucyScope.app
    LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    "$LSREG" -f -R -trusted /Applications/GlucyScope.app
    pluginkit -a /Applications/GlucyScope.app/Contents/PlugIns/GlucyScopeWidgets.appex || true
    open /Applications/GlucyScope.app
    sleep 3
    if pluginkit -m -p com.apple.widgetkit-extension -i com.glucyscope.app.widgets 2>/dev/null | grep -q glucyscope; then
        echo "widget registered OK"
    else
        echo "NOTE: extension not yet in pluginkit DB — check: pluginkit -mAvvv -i com.glucyscope.app.widgets"
    fi
    echo "==> Refreshing widget gallery (no relogin)..."
    killall chronod 2>/dev/null || true
    killall NotificationCenter 2>/dev/null || true
fi

echo "==> Done: $BUNDLE"
echo "    Launch with: open $BUNDLE"
echo "    Widgets: right-click Desktop > Edit Widgets > GlucyScope (use --install for system install + registration)"
