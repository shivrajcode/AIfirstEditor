#!/bin/bash
# Builds dist/AIFirstEditor.app. Pass --open to launch it afterwards.
# Signs with $SIGN_IDENTITY if set, otherwise ad hoc (fine for this Mac, not for giving to other people).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
version=$(cat VERSION)
swift build -c release --product AIFirstEditor
app=dist/AIFirstEditor.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/AIFirstEditor" "$app/Contents/MacOS/"
cp assets/AppIcon.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>AIFirstEditor</string>
  <key>CFBundleDisplayName</key><string>AIFirstEditor</string>
  <key>CFBundleIdentifier</key><string>app.aifirsteditor.mac</string>
  <key>CFBundleExecutable</key><string>AIFirstEditor</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$(git rev-list --count HEAD 2>/dev/null || echo 1)</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSpeechRecognitionUsageDescription</key><string>Your footage is transcribed on this Mac to make captions and to edit by text.</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
plutil -lint -s "$app/Contents/Info.plist"
codesign --force --options runtime --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --strict "$app"
echo "Built $app ($version, $(du -sh "$app" | cut -f1 | tr -d ' '))"
if [ "${1:-}" = "--open" ]; then open "$app"; fi
