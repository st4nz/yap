#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

IDENTITY="${SIGN_IDENTITY:-Yap Local}"
APP="Yap.app"
VERSION="${APP_VERSION:-$(awk -F'"' '/^version =/{print $2; exit}' Cargo.toml)}"

if [ ! -f models/en-fa.tzf ] || [ ! -f models/silero_vad.onnx ]; then
  echo "Models missing in ./models — run ./scripts/download-models.sh first." >&2
  exit 1
fi

cargo build --release

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/models"
cp target/release/yap "$APP/Contents/MacOS/yap"
cp models/en-fa.tzf models/silero_vad.onnx "$APP/Contents/Resources/models/"
if [ -f assets/AppIcon.icns ]; then cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi

cat > "$APP/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>yap</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.st4nz.yap</string>
  <key>CFBundleName</key>
  <string>Yap</string>
  <key>CFBundleDisplayName</key>
  <string>Yap</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>12.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Yap captures audio while you talk and transcribes it locally on your Mac.</string>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
EOF

if security find-identity -v -p codesigning | grep -q "\"$IDENTITY\""; then
  echo "Signing with stable certificate: $IDENTITY"
  codesign --force --deep --sign "$IDENTITY" "$APP"
else
  echo "Certificate '$IDENTITY' not found; falling back to ad-hoc signing (permissions reset on rebuild)."
  codesign --force --deep --sign - "$APP"
fi

echo "Built $APP ($(du -sh "$APP" | cut -f1))"
