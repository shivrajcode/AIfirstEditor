#!/bin/bash
# Runs the test suite. Extra arguments go to `swift test`, e.g. scripts/test.sh --filter EditorCoreTests
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
# Incremental builds under the Command Line Tools lose the Testing macro plugin path, so pass it explicitly.
plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
flags=()
if ! xcodebuild -version >/dev/null 2>&1 && [ -d "$plugins" ]; then
  flags=(-Xswiftc -plugin-path -Xswiftc "$plugins")
fi
swift test ${flags[@]+"${flags[@]}"} "$@"
