#!/bin/bash
# Part of DietImage. Original implementation.
#
# Standalone build of dietimage-png using the same inputs as the Xcode
# command-line tool target: this directory's sources, Vendor/lodepng/lodepng.cpp
# and the zopfli library sources, C++17, -O2, linked against the system zlib.
#
# Output: /private/tmp/claude-501/dietimage-png-build/dietimage-png
# Usage:  bash build.sh [--debug]   (--debug adds -g -fsanitize=address,undefined)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
LODEPNG="$ROOT/Vendor/lodepng"
ZOPFLI="$ROOT/Vendor/zopfli/src/zopfli"
OUT="${DIETIMAGE_BUILD_DIR:-/private/tmp/claude-501/dietimage-png-build}"

COMMON=(-arch arm64 -mmacosx-version-min=26.0 -O2)
EXTRA=()
VENDOR_EXTRA=()
if [[ "${1:-}" == "--debug" ]]; then
  EXTRA=(-g -fsanitize=address,undefined -fno-omit-frame-pointer)
  # zopfli intentionally does unaligned word loads; keep UBSan for our code only.
  VENDOR_EXTRA=(-g -fsanitize=address -fno-omit-frame-pointer)
fi
INCLUDES=(-I"$LODEPNG" -I"$ZOPFLI")
OBJ="$OUT/obj"
BIN="$OUT/dietimage-png"
if [[ ${#EXTRA[@]} -gt 0 ]]; then OBJ="$OUT/obj-debug"; BIN="$OUT/dietimage-png-debug"; fi
mkdir -p "$OBJ"

ZOPFLI_SRCS=(blocksplitter.c cache.c deflate.c gzip_container.c hash.c katajainen.c lz77.c squeeze.c tree.c util.c
             zlib_container.c zopfli_lib.c)
OWN_SRCS=(main.cpp common.cpp png_chunks.cpp color_reduce.cpp filters.cpp deflate_backends.cpp encoder_search.cpp
          png_optimize.cpp quantize.cpp)

OBJS=()
pids=()

compile() {  # compile <compiler> <src> <obj> <flags...>
  local cc="$1" src="$2" obj="$3"
  shift 3
  if [[ ! -f "$obj" || "$src" -nt "$obj" || "$HERE/build.sh" -nt "$obj" || -n "${FORCE:-}" ]]; then
    "$cc" "$@" -c "$src" -o "$obj"
  fi
}

# Vendored code: compiled as-is, warnings not our concern.
for s in "${ZOPFLI_SRCS[@]}"; do
  o="$OBJ/zopfli_${s%.c}.o"
  OBJS+=("$o")
  compile clang "$ZOPFLI/$s" "$o" "${COMMON[@]}" ${VENDOR_EXTRA[@]+"${VENDOR_EXTRA[@]}"} -w "${INCLUDES[@]}" &
  pids+=($!)
done
o="$OBJ/lodepng.o"
OBJS+=("$o")
compile clang++ "$LODEPNG/lodepng.cpp" "$o" -std=c++17 "${COMMON[@]}" ${VENDOR_EXTRA[@]+"${VENDOR_EXTRA[@]}"} -w "${INCLUDES[@]}" &
pids+=($!)

# Our sources: full warnings. Headers changes force a rebuild of our objects.
HEADERS_NEWEST="$(ls -t "$HERE"/*.h | head -n 1)"
for s in "${OWN_SRCS[@]}"; do
  o="$OBJ/${s%.cpp}.o"
  OBJS+=("$o")
  if [[ -f "$o" && "$HEADERS_NEWEST" -nt "$o" ]]; then rm -f "$o"; fi
  compile clang++ "$HERE/$s" "$o" -std=c++17 "${COMMON[@]}" ${EXTRA[@]+"${EXTRA[@]}"} -Wall -Wextra -Wshadow \
    -Wno-unused-parameter "${INCLUDES[@]}" &
  pids+=($!)
done

fail=0
for p in "${pids[@]}"; do wait "$p" || fail=1; done
if [[ $fail -ne 0 ]]; then
  echo "build failed" >&2
  exit 1
fi

clang++ "${COMMON[@]}" ${EXTRA[@]+"${EXTRA[@]}"} "${OBJS[@]}" -lz -o "$BIN"
echo "built $BIN"
