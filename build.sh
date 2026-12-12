#!/usr/bin/env bash
# Build Xeil.app as a macOS bundle. Requires the Swift toolchain only
# (no Xcode); we assemble the bundle by hand.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="Xeil"
APP_VERSION="${XEIL_VERSION:-0.2.2}"
PKG_DIR="$ROOT/XeilApp"
OUT_DIR="$ROOT/build"
APP_DIR="$OUT_DIR/$APP_NAME.app"

BUILD_DATE="${XEIL_BUILD_DATE:-$(date -u '+%Y-%m-%d %H:%M UTC')}"
if [ -n "${XEIL_COMMIT_SHA:-}" ]; then
    COMMIT_SHA="$XEIL_COMMIT_SHA"
else
    COMMIT_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    if [ "$COMMIT_SHA" != "unknown" ]; then
        if ! git -C "$ROOT" diff --quiet -- "$ROOT" 2>/dev/null || \
           ! git -C "$ROOT" diff --cached --quiet -- "$ROOT" 2>/dev/null || \
           [ -n "$(git -C "$ROOT" ls-files --others --exclude-standard -- "$ROOT" 2>/dev/null)" ]; then
            COMMIT_SHA="${COMMIT_SHA}-dirty"
        fi
    fi
fi

echo "==> metadata: version=$APP_VERSION commit=$COMMIT_SHA built=\"$BUILD_DATE\""

cd "$PKG_DIR"
SWIFT_BUILD_ARGS=(-c release)
if [ "${XEIL_ENABLE_AI:-0}" = "1" ]; then
    echo "==> swift build (release, AI Guided Reading enabled)"
    SWIFT_BUILD_ARGS+=(-Xswiftc -DXEIL_AI_GUIDE)
else
    echo "==> swift build (release, core reader)"
fi
swift build "${SWIFT_BUILD_ARGS[@]}"

BIN="$PKG_DIR/.build/release/XeilApp"
if [ ! -x "$BIN" ]; then
    echo "build failed: $BIN missing" >&2
    exit 1
fi

echo "==> assembling $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN" "$APP_DIR/Contents/MacOS/$APP_NAME"

# App icon
if [ -f "$PKG_DIR/Resources/Xeil.icns" ]; then
    cp "$PKG_DIR/Resources/Xeil.icns" "$APP_DIR/Contents/Resources/Xeil.icns"
fi

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Xeil</string>
    <key>CFBundleDisplayName</key><string>Xeil</string>
    <key>CFBundleIdentifier</key><string>dev.moomou.xeil</string>
    <key>CFBundleExecutable</key><string>Xeil</string>
    <key>CFBundleIconFile</key><string>Xeil</string>
    <key>CFBundleIconName</key><string>Xeil</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>$APP_VERSION</string>
    <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
    <key>XeilBuildDate</key><string>$BUILD_DATE</string>
    <key>XeilCommitSHA</key><string>$COMMIT_SHA</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>PDF Document</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Default</string>
            <key>CFBundleTypeExtensions</key>
            <array><string>pdf</string></array>
            <key>CFBundleTypeMIMETypes</key>
            <array><string>application/pdf</string></array>
            <key>LSItemContentTypes</key>
            <array><string>com.adobe.pdf</string></array>
        </dict>
    </array>
</dict>
</plist>
EOF

# Ad-hoc sign the assembled bundle. swift build signs the raw binary, but
# repackaging into the .app invalidates that signature on Apple Silicon and
# Gatekeeper refuses to launch it. Re-sign the whole bundle in-place with an
# ad-hoc identity ("-"). This is not a Developer ID signature (no
# notarization), but it satisfies the kernel's "must be signed" requirement
# and keeps the signature stable across launches (no TCC re-prompts).
echo "==> ad-hoc codesign"
codesign --force --deep --sign - --options runtime "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

echo "==> built: $APP_DIR"

if [ "${XEIL_SKIP_INSTALL:-0}" = "1" ]; then
    echo "==> skipping /Applications install (XEIL_SKIP_INSTALL=1)"
    exit 0
fi

# Install into /Applications (replace existing).
INSTALL_DIR="/Applications/$APP_NAME.app"
if [ -d "$INSTALL_DIR" ]; then
    rm -rf "$INSTALL_DIR"
fi
cp -R "$APP_DIR" "$INSTALL_DIR"

# Strip the quarantine xattr on the installed copy so Gatekeeper doesn't
# show the "Apple cannot check it for malicious software" dialog. This only
# affects this machine's copy; users who download a release still need to
# run `xattr -dr com.apple.quarantine /Applications/Xeil.app` once.
xattr -dr com.apple.quarantine "$INSTALL_DIR" 2>/dev/null || true

echo "==> installed: $INSTALL_DIR"

/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$INSTALL_DIR" 2>/dev/null || true

# Make Xeil the default app for .pdf files. Uses LaunchServices
# LSSetDefaultRoleHandlerForContentType — the same API the Finder
# "Get Info → Open With → Change All…" button calls. Idempotent;
# running it again silently re-asserts the binding.
echo "==> setting Xeil as default PDF handler"
/usr/bin/swift - <<'SWIFT' || echo "   (failed to set default handler; you can set it manually in Finder → Get Info → Open With)"
import CoreServices
import Foundation
let bundleID = "dev.moomou.xeil" as CFString
let status = LSSetDefaultRoleHandlerForContentType(
    "com.adobe.pdf" as CFString, .all, bundleID)
if status != 0 {
    FileHandle.standardError.write(Data("   LSSetDefaultRoleHandlerForContentType returned \(status)\n".utf8))
    exit(1)
}
print("   bound com.adobe.pdf -> \(bundleID)")
SWIFT
