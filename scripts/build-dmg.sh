#!/bin/bash
# Packs dist/AIFirstEditor.app into dist/AIFirstEditor.dmg with a link to Applications, writes its SHA-256
# next to it, then mounts the image and checks the app inside. Run scripts/build-app.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."
name=AIFirstEditor
[ -d "dist/$name.app" ] || { echo "dist/$name.app is missing. Run scripts/build-app.sh first." >&2; exit 1; }
work=$(mktemp -d)
mount="$work/mount"
trap 'hdiutil detach "$mount" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
mkdir "$work/stage" "$mount"
ditto "dist/$name.app" "$work/stage/$name.app"
ln -s /Applications "$work/stage/Applications"

# hdiutil sometimes reports "Resource busy" while the system scans the new volume. Try again, but never carry on without an image.
for try in 1 2 3; do
  if hdiutil create -volname "$name" -srcfolder "$work/stage" -fs HFS+ -format ULMO -ov "dist/$name.dmg"; then break; fi
  [ "$try" -lt 3 ] || { echo "hdiutil failed three times." >&2; exit 1; }
  echo "hdiutil failed, trying again (attempt $((try + 1)) of 3)" >&2
  sleep 5
done
(cd dist && shasum -a 256 "$name.dmg" > "$name.dmg.sha256")

hdiutil attach -nobrowse -readonly -mountpoint "$mount" "dist/$name.dmg" >/dev/null
codesign --verify --strict "$mount/$name.app"
[ "$(lipo -archs "$mount/$name.app/Contents/MacOS/$name")" = arm64 ] || { echo "The app is not arm64 only." >&2; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$mount/$name.app/Contents/Info.plist")" = "$(cat VERSION)" ] ||
  { echo "The app's version does not match VERSION." >&2; exit 1; }
[ "$(readlink "$mount/Applications")" = /Applications ]
hdiutil detach "$mount" >/dev/null
echo "Built dist/$name.dmg ($(stat -f %z "dist/$name.dmg") bytes)"
cat "dist/$name.dmg.sha256"
