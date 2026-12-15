#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$ROOT/dist/Vox.app"

echo "Building Vox (release)..."
cd "$ROOT"
swift build -c release

BIN="$ROOT/.build/release/Vox"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources/worker"

cp "$BIN" "$APP_DIR/Contents/MacOS/Vox"
cp "$ROOT/worker/pyproject.toml" "$ROOT/worker/server.py" "$APP_DIR/Contents/Resources/worker/"

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Vox</string>
    <key>CFBundleIdentifier</key>
    <string>dev.david.vox</string>
    <key>CFBundleName</key>
    <string>Vox</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Vox records audio while you hold Option to attach clips to AI agents or transcribe locally.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Vox uses on-device speech recognition for a lightweight live word preview while you hold Option.</string>
</dict>
</plist>
EOF

# Sign with a stable local code-signing identity if available so macOS TCC
# (Accessibility & Microphone) permissions persist across rebuilds.
SIGN_ID="${VOX_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/1\) /{print $2; exit}')"
fi
if [ -n "$SIGN_ID" ]; then
    echo "Signing with identity: $SIGN_ID"
    codesign --force --deep --sign "$SIGN_ID" "$APP_DIR"
else
    echo "Signing ad-hoc (no local code-signing identity found)"
    codesign --force --deep --sign - "$APP_DIR"
fi

echo "Built: $APP_DIR"
echo "Run:   open \"$APP_DIR\""
