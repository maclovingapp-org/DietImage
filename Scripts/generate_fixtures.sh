#!/bin/bash
# Writes the deterministic, repository-owned fixture set to Fixtures/Generated.
source "$(dirname "$0")/common.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp "$ROOT/Scripts/generate_fixtures_main.swift" "$WORK/main.swift"
xcrun swiftc -O -o "$WORK/generate_fixtures" "$ROOT/DietImageTests/Support/FixtureFactory.swift" "$WORK/main.swift"
"$WORK/generate_fixtures" "$ROOT/Fixtures/Generated"
