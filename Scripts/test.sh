#!/bin/bash
# Runs automated tests. Usage: test.sh [--unit (default) | --ui | --all]
source "$(dirname "$0")/common.sh"
MODE="${1:---unit}"
check_toolchain
ensure_project
RESULTS="$ROOT/Build/TestResults"
mkdir -p "$RESULTS"
run() { # scheme name
  local bundle="$RESULTS/$2-$(date +%Y%m%d-%H%M%S).xcresult"
  log "Testing $1 → $bundle"
  local status=0
  xcodebuild test -project "$PROJECT" -scheme "$1" -configuration Debug -derivedDataPath "$DERIVED" \
    -resultBundlePath "$bundle" > "$RESULTS/$2.log" 2>&1 || status=$?
  grep -E "✔ Test run|✘|error:|Test Suite .* (passed|failed)|Executed [0-9]+ test|PERF " "$RESULTS/$2.log" || true
  [ "$status" -eq 0 ] || fail "$1 tests failed (see $RESULTS/$2.log)."
}
# The unit bundle is a logic-test bundle (no host app), so it runs directly
# under xctest. That avoids testmanagerd, which times out while preparing when
# other projects' UI tests hold it.
run_unit() {
  local products="$DERIVED/Build/Products/Debug" status=0
  log "Building DietImageUnitTests for testing"
  xcodebuild build-for-testing -project "$PROJECT" -scheme DietImageUnitTests -configuration Debug \
    -derivedDataPath "$DERIVED" > "$RESULTS/unit-build.log" 2>&1 || fail "Test build failed (see $RESULTS/unit-build.log)."
  log "Running DietImageTests.xctest"
  DYLD_FRAMEWORK_PATH="$products" DYLD_LIBRARY_PATH="$products" \
    xcrun xctest "$products/DietImageTests.xctest" > "$RESULTS/unit.log" 2>&1 || status=$?
  grep -E "✔ Test run|✘|Test run with|PERF " "$RESULTS/unit.log" || true
  [ "$status" -eq 0 ] || fail "Unit tests failed (see $RESULTS/unit.log)."
}
case "$MODE" in
  --unit) run_unit ;;
  --ui) run DietImageUITests ui ;;
  --all) run_unit; run DietImageUITests ui ;;
  *) fail "usage: test.sh [--unit|--ui|--all]" ;;
esac
log "Tests passed."
