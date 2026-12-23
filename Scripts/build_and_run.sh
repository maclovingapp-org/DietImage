#!/bin/bash
# Builds DietImage and every bundled target, stages a complete .app at
# Build/Products/<Configuration>/Diet Image.app, validates it, installs the
# Release build in /Applications and launches the installed copy.
# Usage: build_and_run.sh [--verify] [--debug] [--no-launch] [--no-install]
source "$(dirname "$0")/common.sh"
CONFIG=Release; VERIFY=0; LAUNCH=1; INSTALL=1
for arg in "$@"; do
  case "$arg" in
    --verify) VERIFY=1 ;;
    --debug) CONFIG=Debug; INSTALL=0 ;;
    --no-launch) LAUNCH=0 ;;
    --no-install) INSTALL=0 ;;
    *) fail "usage: build_and_run.sh [--verify] [--debug] [--no-launch] [--no-install]" ;;
  esac
done
INSTALLED="/Applications/Diet Image.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
check_toolchain
ensure_project
if [ "$VERIFY" -eq 1 ]; then "$ROOT/Scripts/test.sh" --unit; fi

log "Building $CONFIG"
mkdir -p "$ROOT/Build"
status=0
xcodebuild build -project "$PROJECT" -scheme DietImage -configuration "$CONFIG" -derivedDataPath "$DERIVED" \
  -destination 'platform=macOS,arch=arm64' > "$ROOT/Build/build-$CONFIG.log" 2>&1 || status=$?
grep -E "error:|BUILD (SUCCEEDED|FAILED)" "$ROOT/Build/build-$CONFIG.log" | sort -u || true
[ "$status" -eq 0 ] || fail "Build failed (see Build/build-$CONFIG.log)."

BUILT="$DERIVED/Build/Products/$CONFIG/Diet Image.app"
STAGED="$STAGE_ROOT/$CONFIG/Diet Image.app"
log "Staging $STAGED"
mkdir -p "$STAGE_ROOT/$CONFIG"
rm -rf "$STAGED"
ditto "$BUILT" "$STAGED"
"$ROOT/Scripts/verify_bundle.sh" "$STAGED"

quit_running_app() {
  pkill -x "Diet Image" 2>/dev/null || return 0
  for _ in $(seq 1 50); do pgrep -x "Diet Image" >/dev/null || return 0; sleep 0.1; done
  pkill -9 -x "Diet Image" 2>/dev/null || true
}

TARGET="$STAGED"
if [ "$INSTALL" -eq 1 ]; then
  log "Installing $INSTALLED"
  quit_running_app
  # Copy next to the destination first, then swap, so a failed copy never
  # leaves /Applications without the app.
  rm -rf "$INSTALLED.new"
  ditto "$STAGED" "$INSTALLED.new"
  rm -rf "$INSTALLED"
  mv "$INSTALLED.new" "$INSTALLED"
  # Only the installed copy should provide the Finder extension, Services and
  # Open With entries; build-folder copies would otherwise compete with it.
  for copy in "$STAGED" "$BUILT" "$DERIVED/Build/Products/Debug/Diet Image.app"; do
    [ -d "$copy" ] && "$LSREGISTER" -u "$copy" >/dev/null 2>&1 || true
  done
  "$LSREGISTER" -f "$INSTALLED" >/dev/null 2>&1 || true
  pluginkit -a "$INSTALLED/Contents/PlugIns/DietImageQuickAction.appex" "$INSTALLED/Contents/PlugIns/DietImageShare.appex" 2>/dev/null || true
  TARGET="$INSTALLED"
fi

if [ "$LAUNCH" -eq 1 ]; then
  quit_running_app
  log "Launching $TARGET"
  /usr/bin/open -n "$TARGET"
fi
