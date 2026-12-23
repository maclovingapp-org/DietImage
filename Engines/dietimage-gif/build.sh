#!/bin/bash
# Part of DietImage. Original implementation.
#
# Builds the standalone dietimage-gif binary (libSystem only).
# Output: $DIETIMAGE_GIF_BUILD_DIR/dietimage-gif
#         (default /private/tmp/claude-501/dietimage-gif-build/dietimage-gif)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${DIETIMAGE_GIF_BUILD_DIR:-/private/tmp/claude-501/dietimage-gif-build}"
mkdir -p "$OUT_DIR"

SOURCES=(
  main.c
  gif_common.c
  lzw.c
  gif_decode.c
  gif_compose.c
  gif_encode.c
  gif_optimize.c
)

cd "$HERE"
clang -std=c11 -O2 \
  -arch arm64 -mmacosx-version-min=26.0 \
  -Wall -Wextra -Wpedantic -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Werror=implicit-function-declaration \
  -o "$OUT_DIR/dietimage-gif" "${SOURCES[@]}"

echo "built $OUT_DIR/dietimage-gif"
