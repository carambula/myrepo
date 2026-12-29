#!/bin/bash
# Build every iOS app that links MinAppKit, on one runner, and report all the failures together.
# These apps set SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, which MinAppKit's own tests do not exercise.
set -o pipefail

failed=()

# What Xcode has when opened from the Dock. With npm on the PATH, cyc min's bootstrap
# script runs instead of skipping, and the script sandbox stops the build.
XCODE_PATH="/usr/bin:/bin:/usr/sbin:/sbin"

build() {
  local name="$1" project="$2" scheme="$3" destination="${4:-generic/platform=iOS Simulator}"
  echo "::group::Build $name"
  if ! env PATH="$XCODE_PATH" xcodebuild build \
    -project "$project" \
    -scheme "$scheme" \
    -destination "$destination" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    | xcbeautify --renderer github-actions; then
    failed+=("$name")
  fi
  echo "::endgroup::"
}

build "fit min" "apps/fit min/fit min.xcodeproj" "fit min"
build "mov min" "apps/WatchedIt/WatchedIt.xcodeproj" "WatchedIt"
# WatchedItTV is not here: MinAppKit uses iOS-only APIs in SettingsSheet, MinThemePreviewCard
# and CachedAsyncImage, so nothing that links it builds for tvOS yet.
build "pod min" "apps/PodLink/PodLink.xcodeproj" "PodLink"
build "vid min" "apps/YourTube/YourTube.xcodeproj" "YourTube"
build "cyc min" "apps/Cyclismo/Cyclismo Guide.xcodeproj" "Cyclismo Guide"

if [ ${#failed[@]} -gt 0 ]; then
  echo "::error::Did not build: ${failed[*]}"
  exit 1
fi
echo "Built every app."
