#!/bin/bash
# Copies site/ to a folder and fills in the details of a published release.
#   VERSION=0.1.0 BUILD=25 DATE=2026-12-25T10:00:00Z BYTES=4200000 SHA256=<64 hex digits> scripts/build-site.sh <out folder>
# Works on macOS and Linux. Fails if a value is missing or malformed, or if a placeholder is left over.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?usage: build-site.sh <out folder>}
check() { [[ "$2" =~ ^$3$ ]] || { echo "$1 is not valid: '$2'" >&2; exit 1; }; }
check VERSION "${VERSION:-}" '[0-9]+(\.[0-9]+)+'
check BUILD "${BUILD:-}" '[0-9]+'
check DATE "${DATE:-}" '[0-9]{4}-[0-9]{2}-[0-9]{2}T.*Z'
check BYTES "${BYTES:-}" '[1-9][0-9]*'
check SHA256 "${SHA256:-}" '[0-9a-f]{64}'
day=${DATE%%T*}
months=(January February March April May June July August September October November December)
IFS=- read -r y m d <<< "$day"
long="$((10#$d)) ${months[$((10#$m - 1))]} $y"
size=$(awk -v b="$BYTES" 'BEGIN { printf "%.1f MB", b / 1000000 }')   # decimal, as the Finder shows it
rm -rf "$out"
mkdir -p "$out"
cp -R site/. "$out/"
sed -e "s/{{VERSION}}/$VERSION/g" -e "s/{{BUILD}}/$BUILD/g" -e "s/{{DATE_ISO}}/$day/g" -e "s/{{DATE}}/$long/g" \
    -e "s/{{SIZE}}/$size/g" -e "s/{{SHA256}}/$SHA256/g" site/index.html > "$out/index.html"
if grep -n '{{' "$out/index.html"; then echo "Unfilled placeholder in the page." >&2; exit 1; fi
echo "Built $out: version $VERSION, build $BUILD, $long, $size"
