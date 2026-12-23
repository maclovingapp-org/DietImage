#!/bin/bash
# Updates DietImage/Resources/Localizable.xcstrings from the strings the Swift
# compiler extracted during the last build (English is the development language;
# no other language is claimed). Usage: sync_strings.sh [Debug|Release]
source "$(dirname "$0")/common.sh"
CONFIG="${1:-Release}"
INTER="$DERIVED/Build/Intermediates.noindex/DietImage.build/$CONFIG"
files=()
while IFS= read -r file; do files+=("$file"); done < <(find "$INTER/DietImage.build" "$INTER/DietImageKit.build" -name '*.stringsdata' ! -name 'ExtractedAppShortcutsMetadata*' 2>/dev/null)
[ "${#files[@]}" -gt 0 ] || fail "No .stringsdata found; build $CONFIG first."
xcrun xcstringstool sync "$ROOT/DietImage/Resources/Localizable.xcstrings" --stringsdata "${files[@]}"
log "Synced $(python3 -c "import json;print(len(json.load(open('$ROOT/DietImage/Resources/Localizable.xcstrings'))['strings']))") strings from ${#files[@]} files."
