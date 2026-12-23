#!/bin/bash
# Part of DietImage. Original implementation.
#
# Automated test suite for dietimage-png. Builds the engine (build.sh), a
# lodepng-based test helper and an ImageIO checker, generates deterministic
# test images and verifies behaviour. Run with: bash test.sh [--quick]
#   --quick  skips the slow extra/max timing runs on the large image.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
BUILD="${DIETIMAGE_BUILD_DIR:-/private/tmp/claude-501/dietimage-png-build}"
WORK="${DIETIMAGE_TEST_DIR:-/private/tmp/claude-501/dietimage-png-test}"
QUICK=0
[[ "${1:-}" == "--quick" ]] && QUICK=1

E="$BUILD/dietimage-png"
TT="$BUILD/testtool"
IIO="$BUILD/imageio_check"
IN="$WORK/in"
OUT="$WORK/out"

PASS=0
FAIL=0
FAILED_NAMES=()

pass() { PASS=$((PASS + 1)); }
fail() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES+=("$1")
  echo "  FAIL: $1${2:+ ($2)}"
}
check() {  # check <name> <command...>: passes if the command succeeds
  local name="$1"
  shift
  if "$@" >/dev/null 2>&1; then pass; else fail "$name"; fi
}

json_get() {  # json_get <json-line> <key>
  python3 -c 'import json,sys
d=json.loads(sys.argv[1])
v=d[sys.argv[2]]
print(",".join(v) if isinstance(v,list) else (str(v).lower() if isinstance(v,bool) else v))' "$1" "$2"
}
json_valid() {
  python3 -c 'import json,sys
d=json.loads(sys.argv[1])
need=["engine","mode","width","height","inputBytes","outputBytes","colorType","bitDepth","filter","deflate","chunksKept","chunksRemoved","exact"]
if d.get("mode")=="quantize": need += ["colors","quality","mse"]
missing=[k for k in need if k not in d]
sys.exit(1 if missing or d["engine"]!="dietimage-png" else 0)' "$1"
}

echo "== build"
bash "$HERE/build.sh" || { echo "engine build failed"; exit 1; }
clang++ -std=c++17 -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=26.0 -I"$ROOT/Vendor/lodepng" \
  "$HERE/tests/testtool.cpp" "$BUILD/obj/lodepng.o" -lz -o "$TT" || { echo "testtool build failed"; exit 1; }
swiftc -O -o "$IIO" "$HERE/tests/imageio_check.swift" 2>/dev/null || { echo "imageio_check build failed"; exit 1; }

echo "== generate test images"
rm -rf "$WORK"
mkdir -p "$IN" "$OUT"
RGB_ICC="/System/Library/ColorSync/Profiles/Display P3.icc"
GRAY_ICC="/System/Library/ColorSync/Profiles/Generic Gray Gamma 2.2 Profile.icc"
"$TT" gen "$IN" "$RGB_ICC" "$GRAY_ICC" || { echo "generation failed"; exit 1; }
INPUT_SUMS="$(cd "$IN" && shasum *.png)"
IIO_LIST="$WORK/imageio.txt"
: >"$IIO_LIST"

# ---------------------------------------------------------------------------
echo "== CLI basics"
v="$("$E" --version)"; rc=$?
check "version-rc" test $rc -eq 0
check "version-text" test "$v" = "dietimage-png 1.0.0 (lodepng ed6fe58, zopfli 34db040)"
usage_case() {  # usage_case <name> <args...>: expects exit 2 and no output file
  local name="$1"
  shift
  rm -f "$OUT/usage.png"
  "$E" "$@" >/dev/null 2>"$WORK/usage.err"
  local rc=$?
  if [[ $rc -eq 2 && ! -e "$OUT/usage.png" ]]; then pass; else fail "usage-$name" "rc=$rc"; fi
}
usage_case noargs
usage_case badcmd frobnicate "$IN/rgb8.png" "$OUT/usage.png"
usage_case missing-output optimize "$IN/rgb8.png"
usage_case extra-positional optimize "$IN/rgb8.png" "$OUT/usage.png" "$OUT/x.png"
usage_case unknown-option optimize --bogus "$IN/rgb8.png" "$OUT/usage.png"
usage_case bad-effort optimize --effort insane "$IN/rgb8.png" "$OUT/usage.png"
usage_case quality-on-optimize optimize --quality 50-60 "$IN/rgb8.png" "$OUT/usage.png"
usage_case quality-reversed quantize --quality 90-80 "$IN/rgb8.png" "$OUT/usage.png"
usage_case quality-range quantize --quality 50-101 "$IN/rgb8.png" "$OUT/usage.png"
usage_case quality-format quantize --quality 80 "$IN/rgb8.png" "$OUT/usage.png"
usage_case dither-range quantize --dither 1.5 "$IN/rgb8.png" "$OUT/usage.png"
usage_case max-colors-low quantize --max-colors 1 "$IN/rgb8.png" "$OUT/usage.png"
usage_case max-colors-high quantize --max-colors 257 "$IN/rgb8.png" "$OUT/usage.png"
usage_case bad-chunk-name optimize --keep-chunks "iCCP,toolong" "$IN/rgb8.png" "$OUT/usage.png"
usage_case timeout-negative optimize --timeout-hint -1 "$IN/rgb8.png" "$OUT/usage.png"
cp "$IN/rgb8.png" "$WORK/same.png"
"$E" optimize "$WORK/same.png" "$WORK/same.png" >/dev/null 2>&1
rc=$?
check "same-file-refused" test $rc -eq 2
check "same-file-untouched" cmp -s "$WORK/same.png" "$IN/rgb8.png"
# --opt=value form and options after positionals.
o="$("$E" optimize "$IN/gray8.png" "$OUT/eqform.png" --effort=fast --json)"
check "equals-form" test "$(json_get "$o" effort)" = "fast"

# ---------------------------------------------------------------------------
echo "== lossless round trips"
LOSSLESS=(rgb8 rgba8 gray8 gray_alpha8 gray1 gray2 gray4 palette1 palette2 palette4 palette8 rgb16
          rgba16_reducible gray16 gray16_reducible interlaced meta meta_srgb gray_icc rgb_graypixels_icc
          rgb_graypixels transparent_rgb keycolor rgb_trns screenshot graykey palette_bkgd gray16_bkgd tiny1x1
          row1000x1 col1x1000 alltransparent)
for f in "${LOSSLESS[@]}"; do
  for eff in fast normal; do
    o="$("$E" optimize --effort "$eff" --json "$IN/$f.png" "$OUT/${f}_$eff.png" 2>"$WORK/err.txt")"
    rc=$?
    if [[ $rc -ne 0 ]]; then fail "optimize-$f-$eff" "rc=$rc $(cat "$WORK/err.txt")"; continue; fi
    lines="$(printf '%s\n' "$o" | wc -l | tr -d ' ')"
    check "one-json-line-$f-$eff" test "$lines" = "1"
    check "json-valid-$f-$eff" json_valid "$o"
    check "lossless-$f-$eff" "$TT" compare "$IN/$f.png" "$OUT/${f}_$eff.png"
    check "json-size-$f-$eff" test "$(json_get "$o" outputBytes)" = "$(stat -f %z "$OUT/${f}_$eff.png")"
    check "json-exact-$f-$eff" test "$(json_get "$o" exact)" = "true"
    [[ $eff == normal ]] && echo "exact $IN/$f.png $OUT/${f}_$eff.png" >>"$IIO_LIST"
  done
done
for f in rgb8 rgba8 palette8 gray4 rgb16 transparent_rgb meta; do
  o="$("$E" optimize --effort extra "$IN/$f.png" "$OUT/${f}_extra.png" 2>/dev/null)"
  check "lossless-$f-extra" "$TT" compare "$IN/$f.png" "$OUT/${f}_extra.png"
  echo "exact $IN/$f.png $OUT/${f}_extra.png" >>"$IIO_LIST"
done
for f in palette8 gray2 rgba8; do
  "$E" optimize --effort max "$IN/$f.png" "$OUT/${f}_max.png" >/dev/null 2>&1
  check "lossless-$f-max" "$TT" compare "$IN/$f.png" "$OUT/${f}_max.png"
done

# Expected reductions.
color_of() { json_get "$("$E" optimize "$IN/$1.png" "$OUT/ct.png" 2>/dev/null)" "$2"; }
check "reduce-rgba16-to-8bit" test "$(color_of rgba16_reducible bitDepth)" = "8"
check "keep-true-16bit" test "$(color_of rgb16 bitDepth)" = "16"
check "keep-gray16" test "$(color_of gray16 bitDepth)" = "16"
check "reduce-gray16-to-8" test "$(color_of gray16_reducible bitDepth)" = "8"
check "gray-icc-stays-gray" test "$(color_of gray_icc colorType)" = "gray"
ct="$(color_of rgb_graypixels_icc colorType)"
check "rgb-icc-stays-color" test "$ct" = "rgb" -o "$ct" = "palette"
check "gray-pixels-become-gray" test "$(color_of rgb_graypixels colorType)" = "gray"
check "screenshot-palette" test "$(color_of screenshot colorType)" = "palette"
check "keycolor-uses-trns" test "$(color_of keycolor colorType)" = "rgb"
check "graykey-uses-gray" test "$(color_of graykey colorType)" = "gray"
"$E" optimize "$IN/keycolor.png" "$OUT/keycolor_chunks.png" >/dev/null 2>&1
check "keycolor-has-trns" grep -qx tRNS <("$TT" chunks "$OUT/keycolor_chunks.png")

# Transparent pixels: exact by default, may change with --clean-transparent.
o="$("$E" optimize --clean-transparent "$IN/transparent_rgb.png" "$OUT/transparent_clean.png")"
check "clean-transparent-visible-equal" "$TT" compare "$IN/transparent_rgb.png" "$OUT/transparent_clean.png" \
  --ignore-transparent-rgb
check "clean-transparent-alpha-equal" test "$("$TT" alpha "$IN/transparent_rgb.png" "$OUT/transparent_clean.png")" = "0"
s1=$(stat -f %z "$OUT/transparent_rgb_normal.png")
s2=$(stat -f %z "$OUT/transparent_clean.png")
check "clean-transparent-smaller" test "$s2" -lt "$s1"
echo "exact $IN/transparent_rgb.png $OUT/transparent_clean.png" >>"$IIO_LIST"
"$E" optimize --clean-transparent "$IN/rgba8.png" "$OUT/rgba8_clean.png" >/dev/null 2>&1
check "clean-transparent-rgba8" "$TT" compare "$IN/rgba8.png" "$OUT/rgba8_clean.png" --ignore-transparent-rgb

# ---------------------------------------------------------------------------
echo "== chunk keep/strip"
chunks() { "$TT" chunks "$1" | awk '{print $1}' | tr '\n' ' '; }
has_chunk() { "$TT" chunks "$1" | awk '{print $1}' | grep -qx "$2"; }
before() {  # before <file> <a> <b>: first a precedes first b
  "$TT" chunks "$1" | awk -v a="$2" -v b="$3" '$1==a && !ia {ia=NR} $1==b && !ib {ib=NR} END {exit !(ia && ib && ia < ib)}'
}
o="$("$E" optimize "$IN/meta.png" "$OUT/meta_default.png")"
F="$OUT/meta_default.png"
for c in iCCP gAMA cHRM sBIT pHYs; do check "default-keeps-$c" has_chunk "$F" "$c"; done
for c in tEXt zTXt iTXt tIME eXIf bKGD prVt; do check "default-strips-$c" bash -c "! \"$TT\" chunks \"$F\" | awk '{print \$1}' | grep -qx $c"; done
check "json-kept" test "$(json_get "$o" chunksKept)" = "iCCP,gAMA,cHRM,sBIT,pHYs"
check "json-removed" test "$(json_get "$o" chunksRemoved)" = "bKGD,eXIf,tEXt,prVt,zTXt,iTXt,tIME"
check "order-iCCP-before-IDAT" before "$F" iCCP IDAT
check "order-pHYs-before-IDAT" before "$F" pHYs IDAT
sbit_len="$(python3 -c 'import sys
d=open(sys.argv[1],"rb").read(); i=d.find(b"sBIT"); print(int.from_bytes(d[i-4:i],"big"))' "$F")"
check "sbit-reencoded-rgb" test "$sbit_len" = "3"

"$E" optimize --keep-chunks all "$IN/meta.png" "$OUT/meta_all.png" >/dev/null
F="$OUT/meta_all.png"
for c in iCCP gAMA cHRM sBIT pHYs tEXt zTXt iTXt tIME eXIf bKGD prVt; do check "all-keeps-$c" has_chunk "$F" "$c"; done
check "all-two-tEXt" test "$("$TT" chunks "$F" | grep -c '^tEXt')" = "2"
check "all-order-eXIf" before "$F" eXIf IDAT
check "all-order-bKGD" before "$F" bKGD IDAT
check "all-order-tIME-after" before "$F" IDAT tIME
check "all-lossless" "$TT" compare "$IN/meta.png" "$F"
echo "exact $IN/meta.png $F" >>"$IIO_LIST"

"$E" optimize --keep-chunks none "$IN/meta.png" "$OUT/meta_none.png" >/dev/null
check "none-strips-all" test "$(chunks "$OUT/meta_none.png")" = "IHDR IDAT IEND "
"$E" optimize --keep-chunks "" "$IN/meta.png" "$OUT/meta_empty.png" >/dev/null
check "empty-list-strips-all" test "$(chunks "$OUT/meta_empty.png")" = "IHDR IDAT IEND "

o="$("$E" optimize --keep-chunks none --keep-text-keywords "copyright, AUTHOR" "$IN/meta.png" "$OUT/meta_kw.png")"
kw="$("$TT" chunks "$OUT/meta_kw.png" | grep -E '^(tEXt|zTXt|iTXt)' | tr '\n' ',')"
check "keywords-kept" test "$kw" = "tEXt Copyright,iTXt Author,"
check "keywords-json" test "$(json_get "$o" chunksKept)" = "tEXt,iTXt"

"$E" optimize --keep-chunks tEXt,prVt "$IN/meta.png" "$OUT/meta_text.png" >/dev/null
check "keep-tEXt-only" test "$("$TT" chunks "$OUT/meta_text.png" | grep -c '^tEXt')" = "2"
check "keep-unknown-listed" has_chunk "$OUT/meta_text.png" prVt
check "keep-tEXt-no-zTXt" bash -c "! \"$TT\" chunks \"$OUT/meta_text.png\" | grep -q '^zTXt'"

"$E" optimize --keep-chunks bKGD,sBIT "$IN/meta.png" "$OUT/meta_bkgd.png" >/dev/null
check "bkgd-kept" has_chunk "$OUT/meta_bkgd.png" bKGD
check "bkgd-lossless" "$TT" compare "$IN/meta.png" "$OUT/meta_bkgd.png"
echo "valid $IN/meta.png $OUT/meta_bkgd.png" >>"$IIO_LIST"  # color chunks stripped: rendering may differ
"$E" optimize --keep-chunks bKGD "$IN/palette_bkgd.png" "$OUT/palette_bkgd.png" >/dev/null
check "bkgd-palette-type" test "$("$TT" info "$OUT/palette_bkgd.png" | awk '{print $1}')" = "3"
check "bkgd-palette-color" test "$("$TT" bkgd "$OUT/palette_bkgd.png")" = "$("$TT" bkgd "$IN/palette_bkgd.png")"
check "bkgd-palette-lossless" "$TT" compare "$IN/palette_bkgd.png" "$OUT/palette_bkgd.png"
"$E" optimize --keep-chunks bKGD "$IN/gray16_bkgd.png" "$OUT/gray16_bkgd.png" >/dev/null
check "bkgd-forces-16bit" test "$("$TT" info "$OUT/gray16_bkgd.png" | awk '{print $2}')" = "16"
check "bkgd-gray16-color" test "$("$TT" bkgd "$OUT/gray16_bkgd.png")" = "$("$TT" bkgd "$IN/gray16_bkgd.png")"
"$E" optimize "$IN/gray16_bkgd.png" "$OUT/gray16_nobkgd.png" >/dev/null
check "no-bkgd-allows-8bit" test "$("$TT" info "$OUT/gray16_nobkgd.png" | awk '{print $2}')" = "8"
"$E" quantize --keep-chunks bKGD "$IN/meta.png" "$OUT/q_meta_bkgd.png" --quality 0-100 >/dev/null
check "bkgd-quantize-kept" has_chunk "$OUT/q_meta_bkgd.png" bKGD
"$E" optimize "$IN/meta_srgb.png" "$OUT/meta_srgb_d.png" >/dev/null
check "srgb-kept" has_chunk "$OUT/meta_srgb_d.png" sRGB
check "gray-icc-kept" has_chunk "$OUT/gray_icc_normal.png" iCCP
o="$("$E" optimize --keep-chunks all "$IN/meta_badcrc.png" "$OUT/meta_badcrc.png" 2>/dev/null)"
check "bad-ancillary-crc-accepted" test -n "$o"
check "bad-ancillary-crc-lossless" "$TT" compare "$IN/meta.png" "$OUT/meta_badcrc.png"
check "bad-ancillary-crc-dropped" test "$("$TT" chunks "$OUT/meta_badcrc.png" | grep -c '^tEXt')" = "1"
check "bad-ancillary-crc-reported" bash -c "echo '$(json_get "$o" chunksRemoved)' | grep -q tEXt"

# ---------------------------------------------------------------------------
echo "== failures and exit codes"
fail_case() {  # fail_case <name> <expected rc> <stderr pattern or ""> <args...>
  local name="$1" want="$2" pat="$3"
  shift 3
  rm -f "$OUT/fail.png"
  "$E" "$@" >"$WORK/fail.out" 2>"$WORK/fail.err"
  local rc=$?
  local ok=1
  [[ $rc -eq $want ]] || ok=0
  [[ -e "$OUT/fail.png" ]] && ok=0
  [[ -s "$WORK/fail.out" ]] && ok=0
  [[ -n "$pat" ]] && ! grep -q "$pat" "$WORK/fail.err" && ok=0
  [[ $(stat -f %z "$WORK/fail.err") -lt 4096 ]] || ok=0
  if [[ $ok -eq 1 ]]; then pass; else fail "$name" "rc=$rc err=$(head -c 200 "$WORK/fail.err")"; fi
}
for mode in optimize quantize; do
  fail_case "$mode-apng" 3 "animated PNG" $mode "$IN/animated.png" "$OUT/fail.png"
  fail_case "$mode-truncated" 3 "" $mode "$IN/truncated.png" "$OUT/fail.png"
  fail_case "$mode-crc" 3 "" $mode "$IN/corrupt_crc.png" "$OUT/fail.png"
  fail_case "$mode-zlib" 3 "" $mode "$IN/corrupt_zlib.png" "$OUT/fail.png"
  fail_case "$mode-notpng" 3 "" $mode "$IN/notpng.png" "$OUT/fail.png"
  fail_case "$mode-empty" 3 "" $mode "$IN/empty.png" "$OUT/fail.png"
  fail_case "$mode-missing" 3 "" $mode "$IN/does-not-exist.png" "$OUT/fail.png"
done
fail_case "quality-too-low" 4 "quality too low" quantize --quality 95-100 --max-colors 8 "$IN/rgb8.png" "$OUT/fail.png"
fail_case "quality-too-low-large" 4 "quality too low" quantize --quality 90-100 "$IN/large.png" "$OUT/fail.png"
fail_case "missing-output-dir" 5 "" optimize "$IN/rgb8.png" "$WORK/no/such/dir/out.png"
mkdir -p "$WORK/readonly"
chmod 555 "$WORK/readonly"
fail_case "readonly-output-dir" 5 "" optimize "$IN/rgb8.png" "$WORK/readonly/out.png"
chmod 755 "$WORK/readonly"
# An existing output file is not touched when the job fails.
echo "sentinel" >"$OUT/existing.png"
"$E" optimize "$IN/corrupt_crc.png" "$OUT/existing.png" >/dev/null 2>&1
check "existing-output-untouched" test "$(cat "$OUT/existing.png")" = "sentinel"
"$E" quantize --quality 99-100 --max-colors 4 "$IN/rgb8.png" "$OUT/existing.png" >/dev/null 2>&1
check "existing-output-untouched-quality" test "$(cat "$OUT/existing.png")" = "sentinel"
# An existing output file is replaced on success.
"$E" optimize "$IN/gray8.png" "$OUT/existing.png" >/dev/null 2>&1
check "existing-output-replaced" "$TT" compare "$IN/gray8.png" "$OUT/existing.png"

# SIGTERM while working: prompt exit, no temp file, no output.
rm -f "$OUT/sig.png"
"$E" optimize --effort max "$IN/large.png" "$OUT/sig.png" >/dev/null 2>&1 &
pid=$!
sleep 1.5
kill -TERM $pid 2>/dev/null
t0=$(python3 -c 'import time; print(time.time())')
wait $pid
rc=$?
t1=$(python3 -c 'import time; print(time.time())')
check "sigterm-exit" test $rc -eq 143
check "sigterm-prompt" python3 -c "import sys; sys.exit(0 if $t1 - $t0 < 1.0 else 1)"
check "sigterm-no-output" test ! -e "$OUT/sig.png"
# SIGINT during the (short) write phase of a small job: never a partial file.
for i in 1 2 3; do
  "$E" optimize --effort fast "$IN/rgb8.png" "$OUT/sig2.png" >/dev/null 2>&1 &
  p=$!
  sleep 0.0$i
  kill -INT $p 2>/dev/null
  wait $p 2>/dev/null
done
if [[ -e "$OUT/sig2.png" ]]; then check "sigint-output-valid" "$TT" compare "$IN/rgb8.png" "$OUT/sig2.png"; fi
leftovers="$(ls -A "$OUT" "$WORK" | grep -c '^\.dietimage-png-' || true)"
check "no-temp-files-left" test "$leftovers" = "0"

# ---------------------------------------------------------------------------
echo "== quantize"
q_case() {  # q_case <name> <file> <extra args...>: runs quantize, validates palette/json
  local name="$1" f="$2"
  shift 2
  local o
  o="$("$E" quantize --json "$@" "$IN/$f.png" "$OUT/q_$name.png" 2>"$WORK/q.err")"
  local rc=$?
  if [[ $rc -ne 0 ]]; then fail "quantize-$name" "rc=$rc $(cat "$WORK/q.err")"; return 1; fi
  check "q-json-$name" json_valid "$o"
  local info
  info=($("$TT" info "$OUT/q_$name.png"))
  local colors quality mse
  colors="$(json_get "$o" colors)"
  quality="$(json_get "$o" quality)"
  mse="$(json_get "$o" mse)"
  check "q-colors-le-256-$name" test "$colors" -le 256 -a "$colors" -ge 1
  if [[ "${info[0]}" == "3" ]]; then
    check "q-plte-le-256-$name" test "${info[2]}" -le 256
    check "q-plte-eq-colors-$name" test "${info[2]}" = "$colors"
  fi
  check "q-unique-le-colors-$name" test "$("$TT" unique "$OUT/q_$name.png")" -le "$colors"
  check "q-quality-range-$name" test "$quality" -ge 0 -a "$quality" -le 100
  check "q-mse-nonneg-$name" python3 -c "import sys; sys.exit(0 if float('$mse') >= 0 else 1)"
  echo "valid $IN/$f.png $OUT/q_$name.png" >>"$IIO_LIST"
  echo "  $name: colors=$colors quality=$quality mse=$mse type=$(json_get "$o" colorType) bytes=$(json_get "$o" inputBytes)->$(json_get "$o" outputBytes)"
  QJSON="$o"
}
q_case rgb8 rgb8 --quality 0-100
check "q-rgb8-lossy" test "$(json_get "$QJSON" exact)" = "false"
q_case rgb8-16 rgb8 --quality 0-100 --max-colors 16
check "q-maxcolors-16" test "$(json_get "$QJSON" colors)" -le 16
check "q-maxcolors-16-bitdepth" test "$(json_get "$QJSON" bitDepth)" = "4"
q_case rgb8-2 rgb8 --quality 0-100 --max-colors 2
check "q-maxcolors-2" test "$(json_get "$QJSON" colors)" -le 2
q_case rgb8-nodither rgb8 --quality 0-100 --dither 0
q_case rgb8-fulldither rgb8 --quality 0-100 --dither 1
q_case rgb8-default rgb8
q_case rgba8 rgba8 --quality 0-100
check "q-rgba8-has-alpha" test "$(json_get "$QJSON" colorType)" = "palette"
q_case transparent transparent_rgb --quality 0-100
check "q-transparent-alpha-exact" test "$("$TT" alpha "$IN/transparent_rgb.png" "$OUT/q_transparent.png")" = "0"
q_case palette8 palette8
check "q-exact-palette8" test "$(json_get "$QJSON" exact)" = "true"
check "q-exact-palette8-pixels" "$TT" compare "$IN/palette8.png" "$OUT/q_palette8.png"
check "q-exact-quality" test "$(json_get "$QJSON" quality)" = "100"
q_case screenshot screenshot
check "q-exact-screenshot" test "$(json_get "$QJSON" exact)" = "true"
check "q-exact-screenshot-pixels" "$TT" compare "$IN/screenshot.png" "$OUT/q_screenshot.png"
q_case rgb16 rgb16 --quality 0-100
check "q-rgb16-8bit" test "$(json_get "$QJSON" bitDepth)" -le 8
q_case gray-icc gray_icc
check "q-gray-icc-stays-gray" test "$(json_get "$QJSON" colorType)" = "gray"
q_case gray-alpha gray_alpha8 --quality 0-100
ct="$(json_get "$QJSON" colorType)"
check "q-gray-alpha-type" test "$ct" = "palette" -o "$ct" = "gray-alpha"
q_case large large --quality 0-100
q_case tiny tiny1x1
q_case row row1000x1 --quality 0-100
q_case alltransparent alltransparent
check "q-alltransparent-alpha" test "$("$TT" alpha "$IN/alltransparent.png" "$OUT/q_alltransparent.png")" = "0"
check "q-alltransparent-colors" test "$(json_get "$QJSON" colors)" = "1"
# The reported quality should track an independent plain-RGB PSNR measure.
psnr="$("$TT" mse "$IN/rgb8.png" "$OUT/q_rgb8-nodither.png" | awk '{print $2}')"
qn="$(json_get "$("$E" quantize --quality 0-100 --dither 0 "$IN/rgb8.png" "$OUT/q_tmp.png")" quality)"
check "q-quality-consistent" python3 -c "import sys; q=$qn; p=$psnr; sys.exit(0 if abs(q - (p-20)*4) <= 15 else 1)"
# Quality search: a low target needs fewer colors than a high one.
c_lo="$(json_get "$("$E" quantize --quality 0-40 "$IN/rgb8.png" "$OUT/q_tmp.png")" colors)"
c_hi="$(json_get "$("$E" quantize --quality 0-70 "$IN/rgb8.png" "$OUT/q_tmp.png")" colors)"
check "q-search-fewer-colors" test "$c_lo" -lt "$c_hi"
for eff in fast extra max; do
  o="$("$E" quantize --effort $eff --quality 0-100 "$IN/rgba8.png" "$OUT/q_rgba8_$eff.png" 2>/dev/null)"
  check "q-effort-$eff" test -n "$o"
done

# ---------------------------------------------------------------------------
echo "== inputs untouched"
check "inputs-unchanged" test "$(cd "$IN" && shasum *.png)" = "$INPUT_SUMS"

# ---------------------------------------------------------------------------
echo "== timings (large.png 3000x2000 RGB, $(stat -f %z "$IN/large.png") bytes)"
EFFORTS=(fast normal extra max)
[[ $QUICK -eq 1 ]] && EFFORTS=(fast normal)
for eff in "${EFFORTS[@]}"; do
  o="$("$E" optimize --effort "$eff" "$IN/large.png" "$OUT/large_$eff.png")"
  rc=$?
  check "large-$eff" test $rc -eq 0
  check "large-lossless-$eff" "$TT" compare "$IN/large.png" "$OUT/large_$eff.png"
  echo "exact $IN/large.png $OUT/large_$eff.png" >>"$IIO_LIST"
  printf "  optimize %-6s %6s ms  %9s bytes  %s/%s\n" "$eff" "$(json_get "$o" elapsedMs)" "$(json_get "$o" outputBytes)" \
    "$(json_get "$o" filter)" "$(json_get "$o" deflate)"
done
for eff in fast normal; do
  o="$("$E" quantize --effort "$eff" --quality 0-100 "$IN/large.png" "$OUT/large_q_$eff.png")"
  printf "  quantize %-6s %6s ms  %9s bytes  colors=%s quality=%s\n" "$eff" "$(json_get "$o" elapsedMs)" \
    "$(json_get "$o" outputBytes)" "$(json_get "$o" colors)" "$(json_get "$o" quality)"
  echo "valid $IN/large.png $OUT/large_q_$eff.png" >>"$IIO_LIST"
done
if [[ $QUICK -eq 0 ]]; then
  t0=$(python3 -c 'import time; print(time.time())')
  o="$("$E" optimize --effort max --timeout-hint 4 "$IN/large.png" "$OUT/large_budget.png")"
  t1=$(python3 -c 'import time; print(time.time())')
  check "timeout-hint-lossless" "$TT" compare "$IN/large.png" "$OUT/large_budget.png"
  check "timeout-hint-respected" python3 -c "import sys; sys.exit(0 if $t1 - $t0 < 8 else 1)"
  printf "  optimize max --timeout-hint 4: %s ms\n" "$(json_get "$o" elapsedMs)"
fi

# ---------------------------------------------------------------------------
echo "== ImageIO cross-check"
"$IIO" <"$IIO_LIST" >"$WORK/imageio.out"
n_ok=$(grep -c '^OK' "$WORK/imageio.out")
n_all=$(wc -l <"$IIO_LIST" | tr -d ' ')
if [[ "$n_ok" == "$n_all" ]]; then pass; else fail "imageio" "$(grep FAIL "$WORK/imageio.out" | head -5)"; fi
echo "  ImageIO decoded $n_ok/$n_all outputs"

echo
echo "== summary: $PASS passed, $FAIL failed"
if [[ $FAIL -ne 0 ]]; then
  printf '  failed: %s\n' "${FAILED_NAMES[@]}"
  exit 1
fi
exit 0
