#!/bin/bash
# Part of DietImage. Original implementation.
#
# Automated test suite for dietimage-gif.
#
#   bash test.sh            full suite
#   bash test.sh --quick    skip the 800x600x60 performance / memory / signal tests
#
# Builds the engine (build.sh) and the test helpers, generates deterministic
# fixtures (tests/gengif.c with its own independent GIF/LZW writer, plus
# ImageIO-encoded fixtures from tests/imageio_tool.swift), then checks:
#   - LZW encoder/decoder round trips (tests/lzw_selftest.c)
#   - that the reference compositor (tests/refcheck.c, independent from the
#     engine) reproduces Apple ImageIO's composited frames for every fixture
#   - for every valid fixture and every --effort: exit code, JSON, and that the
#     output's composited frames, frame count, delays and loop count are
#     identical to the input's, both with refcheck and with ImageIO
#   - lossy levels (error budget respected, transparency exact)
#   - option handling, error exit codes, atomic output, signal handling
#   - timing, size savings and peak memory
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${DIETIMAGE_GIF_BUILD_DIR:-/private/tmp/claude-501/dietimage-gif-build}"
WORK="${DIETIMAGE_GIF_TEST_DIR:-/private/tmp/claude-501/dietimage-gif-test}"
QUICK=0
[ "${1:-}" = "--quick" ] && QUICK=1
export DIETIMAGE_GIF_BUILD_DIR="$BUILD_DIR"

echo "== build"
bash "$HERE/build.sh" || exit 1
BIN="$BUILD_DIR/dietimage-gif"
CFLAGS=(-std=c11 -O2 -Wall -Wextra)
clang "${CFLAGS[@]}" -o "$BUILD_DIR/gengif" "$HERE/tests/gengif.c" || exit 1
clang "${CFLAGS[@]}" -o "$BUILD_DIR/refcheck" "$HERE/tests/refcheck.c" || exit 1
clang "${CFLAGS[@]}" -I"$HERE" -o "$BUILD_DIR/lzw_selftest" "$HERE/tests/lzw_selftest.c" "$HERE/lzw.c" "$HERE/gif_common.c" || exit 1
swiftc -O -o "$BUILD_DIR/imageio_tool" "$HERE/tests/imageio_tool.swift" || exit 1
GEN="$BUILD_DIR/gengif"
REF="$BUILD_DIR/refcheck"
IIO="$BUILD_DIR/imageio_tool"

rm -rf "$WORK"
mkdir -p "$WORK/in" "$WORK/out" "$WORK/raw" "$WORK/misc"
IN="$WORK/in"
OUT="$WORK/out"

PASS=0
FAIL=0
FAILED=()
ok() { PASS=$((PASS + 1)); }
bad() {
  FAIL=$((FAIL + 1))
  FAILED+=("$1")
  echo "  FAIL: $1${2:+ ($2)}"
}
# check <name> <command...>: passes when the command exits 0
check() {
  local name="$1"
  shift
  local o
  if o=$("$@" 2>&1); then ok; else bad "$name" "$(echo "$o" | tail -1 | cut -c1-160)"; fi
}
jget() { echo "$1" | sed -n "s/.*\"$2\":\([^,}]*\).*/\1/p" | tr -d '"'; }
fsize() { stat -f %z "$1"; }
tol2_for() { local t10=$((20 + 4 * $1)); echo $((t10 * t10 / 100)); }

echo "== LZW self test"
check "lzw_selftest" "$BUILD_DIR/lzw_selftest"

echo "== fixtures"
"$GEN" "$IN" || exit 1
"$IIO" gen "$IN" >/dev/null || exit 1
VALID=()
for f in "$IN"/*.gif; do
  b=$(basename "$f")
  case "$b" in bad_*) ;; *) VALID+=("$b") ;; esac
done
echo "  ${#VALID[@]} valid fixtures, $(ls "$IN"/bad_*.gif | wc -l | tr -d ' ') invalid fixtures"

# Known ImageIO behaviours (documented in README):
#  - a_zero_frame.gif: ImageIO stops decoding at a zero-sized frame.
#  - s_missing_trailer.gif: ImageIO reports no loop count without a trailer.
IO_COMPOSITE_SKIP=" a_zero_frame.gif "
io_extra() { [ "$1" = "s_missing_trailer.gif" ] && echo "allow-missing-loop"; }

echo "== reference compositor vs ImageIO (ImageIO alpha rule applied)"
for b in "${VALID[@]}"; do
  case "$IO_COMPOSITE_SKIP" in *" $b "*) echo "  note: $b skipped (ImageIO stops at zero-sized frames)"; continue ;; esac
  "$REF" raw "$IN/$b" "$WORK/raw/$b.ref" imageio >/dev/null 2>&1
  "$IIO" raw "$IN/$b" "$WORK/raw/$b.io" >/dev/null 2>&1
  if cmp -s "$WORK/raw/$b.ref" "$WORK/raw/$b.io"; then ok; else bad "compositor-vs-imageio $b"; fi
done

echo "== lossless: every fixture x every effort (refcheck + ImageIO)"
for b in "${VALID[@]}"; do
  sum_before=$(cksum < "$IN/$b")
  for e in fast normal extra max; do
    o="$OUT/$e.$b"
    json=$("$BIN" optimize --effort "$e" --json "$IN/$b" "$o" 2>"$WORK/misc/stderr")
    rc=$?
    if [ $rc -ne 0 ]; then bad "optimize $e $b" "rc=$rc $(cat "$WORK/misc/stderr")"; continue; fi
    ok
    if [ "$(jget "$json" mode)" = "lossless" ] && [ "$(jget "$json" outputBytes)" = "$(fsize "$o")" ] &&
      [ "$(jget "$json" inputBytes)" = "$(fsize "$IN/$b")" ] && [ "$(jget "$json" verified)" = "true" ] &&
      [ "$(jget "$json" meanError)" = "0.0000" ] && [ "$(echo "$json" | wc -l | tr -d ' ')" = "1" ]; then ok; else bad "json $e $b" "$json"; fi
    check "refcheck $e $b" "$REF" compare "$IN/$b" "$o"
    check "imageio $e $b" "$IIO" compare "$IN/$b" "$o" 0 $(io_extra "$b")
    [ "$e" = "normal" ] && echo "$b $(fsize "$IN/$b") $(fsize "$o") $(jget "$json" elapsedMs) $(jget "$json" strategy)" >>"$WORK/misc/lossless.txt"
  done
  if [ "$(cksum < "$IN/$b")" = "$sum_before" ]; then ok; else bad "input modified $b"; fi
done

echo "== lossy levels (error budget, exact transparency, ImageIO)"
for L in 20 60 100; do
  T2=$(tol2_for $L)
  for b in "${VALID[@]}"; do
    o="$OUT/lossy$L.$b"
    json=$("$BIN" optimize --lossy $L --json "$IN/$b" "$o" 2>"$WORK/misc/stderr")
    rc=$?
    if [ $rc -ne 0 ]; then bad "lossy$L $b" "rc=$rc $(cat "$WORK/misc/stderr")"; continue; fi
    ok
    check "refcheck lossy$L $b" "$REF" compare "$IN/$b" "$o" "$T2"
    check "imageio lossy$L $b" "$IIO" compare "$IN/$b" "$o" "$T2" $(io_extra "$b")
    echo "$L $b $(fsize "$IN/$b") $(fsize "$o") $(jget "$json" mode) $(jget "$json" meanError) $(jget "$json" elapsedMs)" >>"$WORK/misc/lossy.txt"
  done
done

echo "== options"
X="$IN/a_extensions.gif"
"$BIN" optimize "$X" "$OUT/ext.default.gif" >/dev/null
info=$("$REF" info "$OUT/ext.default.gif")
case "$info" in *"comments=0 appext=0"*"loop=0 "*) ok ;; *"comments=0 appext=0"*) ok ;; *) bad "default strips comments/app extensions" "$info" ;; esac
case "$info" in *"loop=0"*) ok ;; *) bad "loop extension kept when stripping" "$info" ;; esac
"$BIN" optimize --keep-comments "$X" "$OUT/ext.c.gif" >/dev/null
case "$("$REF" info "$OUT/ext.c.gif")" in *"comments=2 appext=0"*) ok ;; *) bad "--keep-comments" ;; esac
"$BIN" optimize --keep-app-extensions "$X" "$OUT/ext.a.gif" >/dev/null
case "$("$REF" info "$OUT/ext.a.gif")" in *"comments=0 appext=2"*) ok ;; *) bad "--keep-app-extensions" ;; esac
"$BIN" optimize --keep-comments --keep-app-extensions "$X" "$OUT/ext.ca.gif" >/dev/null
case "$("$REF" info "$OUT/ext.ca.gif")" in *"comments=2 appext=2"*) ok ;; *) bad "keep both" ;; esac
if grep -q "XMP DataXMP" "$OUT/ext.a.gif" && grep -q "IMGMIN-APPDATA-PAYLOAD" "$OUT/ext.a.gif" &&
  ! grep -q "XMP DataXMP" "$OUT/ext.default.gif" && ! grep -q "IMGMIN-COMMENT" "$OUT/ext.default.gif" &&
  grep -q "IMGMIN-COMMENT-TWO" "$OUT/ext.c.gif"; then ok; else bad "extension payloads"; fi
check "refcheck keep-both" "$REF" compare "$X" "$OUT/ext.ca.gif"
# loop extension handling
"$BIN" optimize "$IN/a_loop3.gif" "$OUT/l3.gif" >/dev/null
case "$("$REF" info "$OUT/l3.gif")" in *"loop=3 "*) ok ;; *) bad "loop count 3 preserved" ;; esac
"$BIN" optimize "$IN/a_noloop.gif" "$OUT/nl.gif" >/dev/null
case "$("$REF" info "$OUT/nl.gif")" in *"loop=none"*) ok ;; *) bad "absent loop stays absent" ;; esac
if ! grep -q "NETSCAPE2.0" "$OUT/nl.gif"; then ok; else bad "no NETSCAPE block added"; fi
"$BIN" optimize "$IN/a_animexts.gif" "$OUT/ax.gif" >/dev/null
if grep -q "ANIMEXTS1.0" "$OUT/ax.gif" && "$REF" info "$OUT/ax.gif" | grep -q "loop=2 "; then ok; else bad "ANIMEXTS1.0 loop kept"; fi
json=$("$BIN" optimize --json "$IN/a_loop0.gif" "$OUT/l0.gif")
if [ "$(jget "$json" loopCount)" = "0" ] && [ "$(jget "$json" hasLoopExtension)" = "true" ]; then ok; else bad "json loop 0"; fi
json=$("$BIN" optimize --json "$IN/a_noloop.gif" "$OUT/nl2.gif")
if [ "$(jget "$json" loopCount)" = "-1" ] && [ "$(jget "$json" hasLoopExtension)" = "false" ]; then ok; else bad "json no loop"; fi
# interlace
for b in s_interlaced.gif a_interlaced.gif; do
  json=$("$BIN" optimize --json "$IN/$b" "$OUT/il.$b")
  n_in=$("$REF" info "$IN/$b" | sed 's/.*interlaced=\([0-9]*\).*/\1/')
  case "$("$REF" info "$OUT/il.$b")" in *"interlaced=0 "*) ok ;; *) bad "default de-interlaces $b" ;; esac
  [ "$(jget "$json" interlacedInput)" = "true" ] && ok || bad "json interlacedInput $b"
  "$BIN" optimize --keep-interlace "$IN/$b" "$OUT/ilk.$b" >/dev/null
  case "$("$REF" info "$OUT/ilk.$b")" in *"interlaced=$n_in "*) ok ;; *) bad "--keep-interlace $b" ;; esac
  check "refcheck keep-interlace $b" "$REF" compare "$IN/$b" "$OUT/ilk.$b"
  check "imageio keep-interlace $b" "$IIO" compare "$IN/$b" "$OUT/ilk.$b"
done
# GIF87a static input with no extensions stays GIF87a
"$BIN" optimize "$IN/s87_2c.gif" "$OUT/v87.gif" >/dev/null
[ "$(head -c 6 "$OUT/v87.gif")" = "GIF87a" ] && ok || bad "GIF87a kept for extension-less output"
# option forms
check "--lossy=40 form" "$BIN" optimize --lossy=40 --effort=fast "$IN/s_16c.gif" "$OUT/eqform.gif"
check "options after paths" "$BIN" optimize "$IN/s_16c.gif" "$OUT/after.gif" --json --effort max

echo "== error handling and exit codes"
expect_rc() { # expect_rc <name> <rc> <command...>
  local name="$1" want="$2"
  shift 2
  "$@" >/dev/null 2>"$WORK/misc/err"
  local got=$?
  local errlen
  errlen=$(wc -c <"$WORK/misc/err" | tr -d ' ')
  if [ "$got" = "$want" ] && [ "$errlen" -lt 4096 ]; then ok; else bad "$name" "rc=$got want=$want"; fi
}
for b in "$IN"/bad_*.gif; do
  n=$(basename "$b")
  rm -f "$OUT/$n"
  expect_rc "corrupt input $n" 3 "$BIN" optimize --json "$b" "$OUT/$n"
  [ -e "$OUT/$n" ] && bad "no output for $n" || ok
done
v=$("$BIN" --version)
[ "$v" = "dietimage-gif 1.0.0" ] && ok || bad "--version" "$v"
expect_rc "--version rc" 0 "$BIN" --version
expect_rc "--help rc" 0 "$BIN" --help
expect_rc "no args" 2 "$BIN"
expect_rc "unknown command" 2 "$BIN" squash a b
expect_rc "missing paths" 2 "$BIN" optimize "$IN/s_16c.gif"
expect_rc "too many paths" 2 "$BIN" optimize "$IN/s_16c.gif" "$OUT/a.gif" "$OUT/b.gif"
expect_rc "bad effort" 2 "$BIN" optimize --effort turbo "$IN/s_16c.gif" "$OUT/x.gif"
expect_rc "lossy > 100" 2 "$BIN" optimize --lossy 101 "$IN/s_16c.gif" "$OUT/x.gif"
expect_rc "lossy negative" 2 "$BIN" optimize --lossy -1 "$IN/s_16c.gif" "$OUT/x.gif"
expect_rc "lossy not a number" 2 "$BIN" optimize --lossy abc "$IN/s_16c.gif" "$OUT/x.gif"
expect_rc "lossy missing value" 2 "$BIN" optimize "$IN/s_16c.gif" "$OUT/x.gif" --lossy
expect_rc "unknown option" 2 "$BIN" optimize --frobnicate "$IN/s_16c.gif" "$OUT/x.gif"
expect_rc "missing input" 2 "$BIN" optimize "$IN/does_not_exist.gif" "$OUT/x.gif"
cp "$IN/s_16c.gif" "$WORK/misc/same.gif"
s1=$(cksum <"$WORK/misc/same.gif")
expect_rc "output == input" 2 "$BIN" optimize "$WORK/misc/same.gif" "$WORK/misc/same.gif"
[ "$(cksum <"$WORK/misc/same.gif")" = "$s1" ] && ok || bad "input untouched when output == input"
expect_rc "output dir missing" 5 "$BIN" optimize "$IN/s_16c.gif" "$WORK/misc/nope/out.gif"
mkdir -p "$WORK/misc/ro"
chmod 555 "$WORK/misc/ro"
expect_rc "read-only output dir" 5 "$BIN" optimize "$IN/s_16c.gif" "$WORK/misc/ro/out.gif"
[ -z "$(ls -A "$WORK/misc/ro")" ] && ok || bad "nothing left in read-only dir"
chmod 755 "$WORK/misc/ro"
mkdir -p "$WORK/misc/isdir.gif"
expect_rc "output is a directory" 5 "$BIN" optimize "$IN/s_16c.gif" "$WORK/misc/isdir.gif"
# existing output is replaced atomically
echo "old" >"$WORK/misc/replace.gif"
check "replace existing output" "$BIN" optimize "$IN/s_16c.gif" "$WORK/misc/replace.gif"
check "replaced output valid" "$REF" compare "$IN/s_16c.gif" "$WORK/misc/replace.gif"
leftovers=$(find "$OUT" "$WORK/misc" -name '.*imgmin-*' | wc -l | tr -d ' ')
[ "$leftovers" = "0" ] && ok || bad "temporary files left behind" "$leftovers"

echo "== timing: 400x300x60 animation"
for e in fast normal extra max; do
  json=$("$BIN" optimize --effort $e --json "$IN/a_large_400x300x60.gif" "$OUT/t.$e.gif")
  echo "  effort=$e: $(jget "$json" inputBytes) -> $(jget "$json" outputBytes) bytes in $(jget "$json" elapsedMs) ms ($(jget "$json" strategy))"
  echo "$e $(jget "$json" inputBytes) $(jget "$json" outputBytes) $(jget "$json" elapsedMs)" >>"$WORK/misc/timing.txt"
done
ms=$(awk '$1=="normal"{print $4}' "$WORK/misc/timing.txt")
if awk -v m="$ms" 'BEGIN{exit !(m < 2000)}'; then ok; else bad "normal effort under 2 s" "$ms ms"; fi

if [ $QUICK -eq 0 ]; then
  echo "== 800x600x60: speed, memory, correctness"
  "$GEN" "$WORK/misc" --huge
  H="$WORK/misc/perf_800x600x60.gif"
  /usr/bin/time -l "$BIN" optimize --json "$H" "$OUT/perf.gif" >"$WORK/misc/perf.json" 2>"$WORK/misc/perf.time"
  rc=$?
  [ $rc -eq 0 ] && ok || bad "800x600x60 optimize" "rc=$rc"
  rss=$(awk '/maximum resident set size/{print $1}' "$WORK/misc/perf.time")
  json=$(cat "$WORK/misc/perf.json")
  echo "  $(jget "$json" inputBytes) -> $(jget "$json" outputBytes) bytes, $(jget "$json" elapsedMs) ms, peak RSS $((rss / 1048576)) MB"
  [ "$rss" -lt $((400 * 1048576)) ] && ok || bad "800x600x60 memory" "$rss"
  check "refcheck 800x600x60" "$REF" compare "$H" "$OUT/perf.gif"
  check "imageio 800x600x60" "$IIO" compare "$H" "$OUT/perf.gif"

  echo "== AddressSanitizer/UBSan build: all fixtures, then mutated inputs"
  ASAN="$BUILD_DIR/dietimage-gif-asan"
  clang -std=c11 -g -O1 -fsanitize=address,undefined -fno-sanitize-recover=undefined -o "$ASAN" \
    "$HERE"/main.c "$HERE"/gif_common.c "$HERE"/lzw.c "$HERE"/gif_decode.c "$HERE"/gif_compose.c \
    "$HERE"/gif_encode.c "$HERE"/gif_optimize.c || exit 1
  clang "${CFLAGS[@]}" -o "$BUILD_DIR/mutate" "$HERE/tests/mutate.c" || exit 1
  san_runs=0
  san_bad=0
  for f in "$IN"/*.gif; do
    for args in "--effort fast" "--effort max" "--lossy 70" "--keep-interlace --keep-comments --keep-app-extensions"; do
      # shellcheck disable=SC2086
      "$ASAN" optimize $args "$f" "$WORK/misc/asan.gif" >/dev/null 2>"$WORK/misc/asan.err"
      rc=$?
      san_runs=$((san_runs + 1))
      if { [ $rc -ne 0 ] && [ $rc -ne 3 ]; } || grep -q "Sanitizer\|runtime error" "$WORK/misc/asan.err"; then
        san_bad=$((san_bad + 1))
        echo "  sanitizer/exit problem: $(basename "$f") $args rc=$rc"
      fi
    done
  done
  [ $san_bad -eq 0 ] && ok || bad "sanitizer sweep" "$san_bad of $san_runs"
  fz_ok=0
  fz_rej=0
  fz_bad=0
  fi_idx=0
  for b in s_16c s_transparent s_interlaced a_disp2_partial a_mixed a_transparent_holes a_extensions io_ui_loop3 io_sprite_alpha a_local_tables; do
    fi_idx=$((fi_idx + 1))
    for s in $(seq 1 60); do
      "$BUILD_DIR/mutate" "$IN/$b.gif" "$WORK/misc/fz.gif" "$((fi_idx * 1000 + s))" 2>/dev/null || continue
      L=$(((s % 3) * 40))
      "$ASAN" optimize --lossy $L "$WORK/misc/fz.gif" "$WORK/misc/fz.out.gif" >/dev/null 2>"$WORK/misc/fz.err"
      rc=$?
      if grep -q "Sanitizer\|runtime error" "$WORK/misc/fz.err"; then
        fz_bad=$((fz_bad + 1))
        cp "$WORK/misc/fz.gif" "$WORK/misc/crash_${b}_$s.gif"
      elif [ $rc -eq 0 ]; then
        T2=0
        [ $L -gt 0 ] && T2=$(tol2_for $L)
        if "$REF" compare "$WORK/misc/fz.gif" "$WORK/misc/fz.out.gif" "$T2" >/dev/null 2>&1; then fz_ok=$((fz_ok + 1)); else
          # refcheck exits 2 when it cannot decode the mutated input itself; that is not an engine failure
          "$REF" info "$WORK/misc/fz.gif" >/dev/null 2>&1 && fz_bad=$((fz_bad + 1))
        fi
      elif [ $rc -eq 3 ] || [ $rc -eq 6 ]; then
        fz_rej=$((fz_rej + 1))
      else
        fz_bad=$((fz_bad + 1))
      fi
    done
  done
  echo "  mutated inputs: $fz_ok optimized and verified, $fz_rej rejected, $fz_bad problems"
  [ $fz_bad -eq 0 ] && ok || bad "mutation fuzzing" "$fz_bad problems"

  echo "== SIGTERM / SIGINT cleanup"
  for sig in TERM INT; do
    rm -f "$WORK/misc/sig.gif"
    "$BIN" optimize --effort max --lossy 50 "$H" "$WORK/misc/sig.gif" &
    pid=$!
    sleep 0.3
    kill -$sig $pid 2>/dev/null
    wait $pid
    rc=$?
    want=$((128 + $([ $sig = TERM ] && echo 15 || echo 2)))
    if [ $rc -eq $want ]; then ok; else bad "SIG$sig exit code" "rc=$rc want=$want"; fi
    [ -e "$WORK/misc/sig.gif" ] && bad "no output after SIG$sig" || ok
    left=$(find "$WORK/misc" -name '.*imgmin-*' | wc -l | tr -d ' ')
    [ "$left" = "0" ] && ok || bad "temp file removed after SIG$sig"
  done
fi

echo
echo "== lossless savings (effort normal)"
printf "  %-26s %10s %10s %8s %9s  %s\n" file input output saved ms strategy
while read -r b i o ms st; do
  printf "  %-26s %10d %10d %7.1f%% %9s  %s\n" "$b" "$i" "$o" "$(awk -v i="$i" -v o="$o" 'BEGIN{print 100*(1-o/i)}')" "$ms" "$st"
done <"$WORK/misc/lossless.txt"
awk '{i+=$2; o+=$3} END{printf "  TOTAL %d -> %d bytes (%.1f%% smaller)\n", i, o, 100*(1-o/i)}' "$WORK/misc/lossless.txt"
echo
echo "== lossy savings (effort normal)"
for L in 20 60 100; do
  awk -v L=$L '$1==L{i+=$3; o+=$4; e+=$6; n++} END{printf "  lossy %3d: %d -> %d bytes (%.1f%% smaller), mean abs error avg %.3f\n", L, i, o, 100*(1-o/i), e/n}' "$WORK/misc/lossy.txt"
done
for b in a_large_400x300x60.gif io_large_400x300x60.gif io_ui_loop0.gif a_mostly_static.gif; do
  line=""
  for L in 20 60 100; do
    line="$line $(awk -v L=$L -v b=$b '$1==L && $2==b{printf "L%d=%d(err %.2f)", L, $4, $6}' "$WORK/misc/lossy.txt")"
  done
  echo "  $b lossless=$(awk -v b=$b '$1==b{print $3}' "$WORK/misc/lossless.txt")$line"
done

echo
echo "RESULT: $PASS passed, $FAIL failed"
if [ $FAIL -ne 0 ]; then
  printf '  - %s\n' "${FAILED[@]}"
  exit 1
fi
exit 0
