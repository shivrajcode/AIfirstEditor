# Sourced by the other scripts. Picks an SDK that works with what is installed.
#
# From the macOS 27 SDK on, SwiftUI's @State is a macro whose plugin ships only with full Xcode.
# With just the Command Line Tools we build against the 26.x SDK, where it is a plain property wrapper.
if [ -z "${SDKROOT:-}" ] && ! xcodebuild -version >/dev/null 2>&1; then
  for sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk; do
    [ -d "$sdk" ] && export SDKROOT="$sdk"
  done
  if [ -z "${SDKROOT:-}" ]; then
    echo "Need either Xcode 26+ or a macOS 26 SDK in the Command Line Tools." >&2
    exit 1
  fi
fi
