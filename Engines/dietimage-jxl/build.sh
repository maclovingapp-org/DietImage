#!/bin/bash
# Part of DietImage. Original implementation.
#
# Standalone build of dietimage-jxl with the same inputs as the Xcode
# targets: the sources in library_sources.txt (libjxl 0.12.0 with highway,
# brotli and skcms) compiled as a static library, plus this directory's engine
# and Vendor/lodepng for PNG input. C/C++17, -O2, arm64.
#
# Output: $DIETIMAGE_BUILD_DIR (default /private/tmp/claude-501/dietimage-jxl-build)/dietimage-jxl
# Usage:  bash build.sh [--library-only]

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="${DIETIMAGE_BUILD_DIR:-/private/tmp/claude-501/dietimage-jxl-build}"
OBJ="$OUT/obj"
mkdir -p "$OBJ"

COMMON=(-arch arm64 -mmacosx-version-min=26.0 -O2 -fno-exceptions)
DEFINES=(-DJXL_STATIC_DEFINE -DJXL_CMS_STATIC_DEFINE -DJXL_THREADS_STATIC_DEFINE -DHWY_STATIC_DEFINE
         -DJPEGXL_ENABLE_SKCMS=1 -DJPEGXL_ENABLE_TRANSCODE_JPEG=1 -DJPEGXL_ENABLE_BOXES=1)
INCLUDES=(-I"$HERE/generated" -I"$ROOT/Vendor/libjxl" -I"$ROOT/Vendor/libjxl/lib/include" -I"$ROOT/Vendor/libjxl/lib"
          -I"$ROOT/Vendor/highway" -I"$ROOT/Vendor/brotli/c/include" -I"$ROOT/Vendor/skcms" -I"$ROOT/Vendor/lodepng")

compile() {  # compile <source> <object>
  local src="$1" obj="$2"
  [[ "$obj" -nt "$src" ]] && return 0
  case "$src" in
    *.c) clang "${COMMON[@]}" -std=c11 "${DEFINES[@]}" "${INCLUDES[@]}" -c "$src" -o "$obj" ;;
    *) clang++ "${COMMON[@]}" -std=c++17 "${DEFINES[@]}" "${INCLUDES[@]}" -c "$src" -o "$obj" ;;
  esac
}

LIB_OBJS=()
jobs_running=0
while IFS= read -r line; do
  [[ -z "$line" || "$line" == \#* ]] && continue
  obj="$OBJ/$(echo "$line" | tr '/' '_').o"
  LIB_OBJS+=("$obj")
  compile "$ROOT/$line" "$obj" &
  jobs_running=$((jobs_running + 1))
  # macOS ships bash 3.2 (no `wait -n`): compile in batches of 12.
  if (( jobs_running >= 12 )); then wait; jobs_running=0; fi
done < "$HERE/library_sources.txt"
wait
rm -f "$OUT/libjxl-dietimage.a"
libtool -static -o "$OUT/libjxl-dietimage.a" "${LIB_OBJS[@]}" 2>/dev/null
echo "built $OUT/libjxl-dietimage.a"
[[ "${1:-}" == "--library-only" ]] && exit 0

ENGINE_OBJS=()
for src in "$HERE/main.cpp" "$ROOT/Vendor/lodepng/lodepng.cpp"; do
  obj="$OBJ/engine_$(basename "$src").o"
  clang++ "${COMMON[@]}" -fexceptions -std=c++17 "${DEFINES[@]}" "${INCLUDES[@]}" -c "$src" -o "$obj"
  ENGINE_OBJS+=("$obj")
done
clang++ "${COMMON[@]}" -o "$OUT/dietimage-jxl" "${ENGINE_OBJS[@]}" "$OUT/libjxl-dietimage.a"
echo "built $OUT/dietimage-jxl"
