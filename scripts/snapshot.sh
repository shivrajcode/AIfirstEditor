#!/bin/bash
# Draws a screen to a PNG without opening a window.
#   scripts/snapshot.sh <screen> <out.png>
# Screens: home, settings, or a side panel: library styles audio captions text effects transcript adjust.
# Add a clip kind to select a clip: adjust:video adjust:text adjust:caption adjust:audio
# Optional: AIFE_LIGHT=1 (light theme), AIFE_SIZE=1440x900, AIFE_WAIT=3 (seconds), AIFE_MEDIA=<folder with the demo clips>
# The preview video itself stays black here: it is drawn by the system's video layer.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
swift build -j "${JOBS:-2}" 2>&1 | grep -E "error:|warning: unused|Build complete" || true
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
AIFE_HOME="$home" AIFE_SCREEN="$1" AIFE_SNAPSHOT="$2" "$(swift build --show-bin-path)/AIFirstEditor"
echo "wrote $2"
