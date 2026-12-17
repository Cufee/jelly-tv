#!/bin/bash
# Runs the unit tests against an optimized (Release) build on the tvOS Simulator.
#
# Usage: Scripts/test_release.sh [TestName ...]     (no names = the whole unit suite)
# Environment: SIMULATOR_ID, DERIVED_DATA
set -euo pipefail
cd "$(dirname "$0")/.."

simulator="${SIMULATOR_ID:?Set SIMULATOR_ID to a tvOS simulator from xcrun simctl list devices available}"
derived="${DERIVED_DATA:-.build/release-tests}"
only=()
for name in "$@"; do only+=("-only-testing:JellyTVTests/JellyTVTests/$name"); done
[ ${#only[@]} -eq 0 ] && only=("-only-testing:JellyTVTests")

xcodebuild test -project JellyTV.xcodeproj -scheme JellyTV \
  -configuration Release ENABLE_TESTABILITY=YES \
  -destination "platform=tvOS Simulator,id=$simulator" -derivedDataPath "$derived" "${only[@]}"
