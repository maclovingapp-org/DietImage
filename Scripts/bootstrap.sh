#!/bin/bash
# Prepares a fresh checkout: verifies the toolchain, verifies (and if needed
# re-downloads) pinned third-party sources by SHA-256, resolves Swift packages
# and generates deterministic fixtures. Needs network only when sources or the
# Sparkle package are missing. Nothing is installed system-wide.
source "$(dirname "$0")/common.sh"
check_toolchain

cd "$ROOT/Vendor"
mkdir -p _downloads
while read -r archive url folder; do
  [[ -z "${archive:-}" || "$archive" == \#* ]] && continue
  if [ ! -f "_downloads/$archive" ]; then
    log "Downloading $archive"
    curl -fsSL -o "_downloads/$archive" "$url"
  fi
  expected="$(grep " $archive\$" SOURCES.sha256 | awk '{print $1}')"
  actual="$(shasum -a 256 "_downloads/$archive" | awk '{print $1}')"
  [ "$expected" = "$actual" ] || fail "Checksum mismatch for $archive (expected $expected, got $actual)."
  if [ ! -d "$folder" ]; then
    log "Extracting $archive"
    mkdir -p "$folder" && tar -xzf "_downloads/$archive" -C "$folder" --strip-components 1
  fi
  log "Verified $archive"
done < SOURCES.txt

ensure_project
log "Resolving Swift packages (Sparkle)"
xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme DietImage -derivedDataPath "$DERIVED" -quiet

log "Generating fixtures"
"$ROOT/Scripts/generate_fixtures.sh"
log "Bootstrap complete. Next: Scripts/build_and_run.sh"
