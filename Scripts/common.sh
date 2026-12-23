#!/bin/bash
# Shared helpers for DietImage scripts. Sourced, never executed directly.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT="$ROOT/DietImage.xcodeproj"
DERIVED="$ROOT/Build/DerivedData"
STAGE_ROOT="$ROOT/Build/Products"

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
fail() { printf '\033[1;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

xcconfig_value() { # key
  grep -E "^$1 *=" "$ROOT/Config/Version.xcconfig" | head -1 | sed -E 's/^[^=]*= *//; s/ *$//'
}

check_toolchain() {
  [ "$(uname -m)" = "arm64" ] || fail "Diet Image builds for Apple silicon (arm64) only."
  command -v xcodebuild >/dev/null || fail "Xcode is not installed or xcode-select points elsewhere."
  # Capture the whole output first: piping xcodebuild into `head` can end it
  # with SIGPIPE, which `pipefail` turns into a silent exit 141.
  local xcode_version xcode_major
  xcode_version="$(xcodebuild -version)"; xcode_version="${xcode_version%%$'\n'*}"
  xcode_major="$(awk '{print $2}' <<<"$xcode_version" | cut -d. -f1)"
  [ "${xcode_major:-0}" -ge 26 ] || fail "Xcode 26 or later is required (found $xcode_version)."
  local sdk
  sdk="$(xcrun --sdk macosx --show-sdk-version)"
  [ "${sdk%%.*}" -ge 26 ] || fail "The macOS 26 SDK or later is required (found $sdk)."
  log "Toolchain: $xcode_version, macOS SDK $sdk, $(uname -m)"
}

ensure_project() {
  if [ ! -d "$PROJECT" ] || [ "$ROOT/project.yml" -nt "$PROJECT/project.pbxproj" ]; then
    command -v xcodegen >/dev/null || fail "DietImage.xcodeproj is missing or stale and xcodegen isn't installed (developer-only dependency)."
    log "Generating Xcode project from project.yml"
    (cd "$ROOT" && xcodegen generate --quiet)
  fi
}
