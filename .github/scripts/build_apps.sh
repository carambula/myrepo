#!/bin/bash
# Build every app that links MinAppKit, on one runner, and report all the failures together.
# These apps set SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor, which MinAppKit's own tests do not exercise.
set -o pipefail

failed=()

build() {
  local name="$1" project="$2" scheme="$3" destination="${4:-generic/platform=iOS Simulator}"
  echo "::group::Build $name"
  if ! xcodebuild build \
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
build "mov min TV" "apps/WatchedIt/WatchedIt.xcodeproj" "WatchedItTV" "generic/platform=tvOS Simulator"
build "pod min" "apps/PodLink/PodLink.xcodeproj" "PodLink"
build "vid min" "apps/YourTube/YourTube.xcodeproj" "YourTube"
build "cyc min" "apps/Cyclismo/Cyclismo Guide.xcodeproj" "Cyclismo Guide"

if [ ${#failed[@]} -gt 0 ]; then
  echo "::error::Did not build: ${failed[*]}"
  exit 1
fi
echo "Built every app."
