#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift test --package-path LetterboxdKit
if ! command -v xcodebuild >/dev/null; then
  echo "Portable tests passed. Apple builds and SwiftData tests require Xcode." >&2
  exit 2
fi

# Pass IOS_DESTINATION to use a particular installed iOS 26.1+ simulator.
destination="${IOS_DESTINATION:-$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
for runtime, phones in reversed(list(devices.items())):
    if ".iOS-" not in runtime:
        continue
    version = tuple(map(int, runtime.split(".iOS-")[-1].split("-")))
    if version < (26, 1):
        continue
    for device in phones:
        if device["name"].startswith("iPhone"):
            print("platform=iOS Simulator,id=" + device["udid"])
            sys.exit(0)
sys.exit("Install an iOS 26.1+ iPhone simulator or set IOS_DESTINATION.")
')}"
common=(-project WatchedIt.xcodeproj CODE_SIGNING_ALLOWED=NO SKIP_CLOUD_BOOTSTRAP=1 SKIP_BOOTSTRAP_ENRICH=1)
xcodebuild test "${common[@]}" -scheme WatchedIt -destination "$destination" \
  -only-testing:WatchedItTests/LetterboxdActionTests \
  -only-testing:WatchedItTests/LetterboxdPartnerTests \
  -only-testing:WatchedItTests/MovLibraryContractTests
xcodebuild build "${common[@]}" -scheme WatchedItTV -destination "generic/platform=tvOS Simulator"
