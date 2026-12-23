#!/bin/bash
# Measures launch time, idle CPU/memory, queue insertion, main-thread stalls
# and batch throughput of the staged Release app. Results are appended to
# Build/Performance/results-<timestamp>.txt. Datasets live in /private/tmp.
# Usage: measure_performance.sh [ordinary-count] [large-count]
source "$(dirname "$0")/common.sh"
ORDINARY="${1:-1000}"; LARGE="${2:-300}"
APP="$STAGE_ROOT/Release/Diet Image.app"
[ -d "$APP" ] || fail "Build the app first: Scripts/build_and_run.sh --no-launch"
DATA="${DIETIMAGE_PERF_DATA:-/private/tmp/dietimage-perf}"
OUT="$ROOT/Build/Performance"; mkdir -p "$OUT"
RESULT="$OUT/results-$(date +%Y%m%d-%H%M%S).txt"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

cp "$ROOT/Scripts/perf_dataset_main.swift" "$WORK/main.swift"
xcrun swiftc -O -o "$WORK/perf_dataset" "$ROOT/DietImageTests/Support/FixtureFactory.swift" "$WORK/main.swift"
[ -d "$DATA/ordinary-src" ] || "$WORK/perf_dataset" ordinary "$DATA/ordinary-src" "$ORDINARY"
[ "$LARGE" -eq 0 ] || [ -d "$DATA/large-src" ] || "$WORK/perf_dataset" large "$DATA/large-src" "$LARGE"

# Only this run's app process (PID set after launch) so older runs never mix in.
APP_PID=""
metrics() { /usr/bin/log show --last "${1:-10m}" --style compact --predicate "subsystem == \"com.macloving.dietimage\" AND category == \"performance\"${APP_PID:+ AND processID == $APP_PID}" 2>/dev/null | grep -o 'metric .*' ; }
pid_of() { pgrep -x "Diet Image" | head -1; }
sample() { # label seconds
  local pid; pid="$(pid_of)"; local end=$((SECONDS + $2)); local max_cpu=0 max_rss=0 total=0 n=0
  while [ $SECONDS -lt $end ]; do
    read -r cpu rss < <(ps -o %cpu=,rss= -p "$pid" | awk '{print $1, $2}')
    total=$(echo "$total + $cpu" | bc); n=$((n+1))
    max_cpu=$(echo "if ($cpu > $max_cpu) $cpu else $max_cpu" | bc)
    [ "${rss%.*}" -gt "$max_rss" ] && max_rss="${rss%.*}"
    sleep 1
  done
  echo "$1: avg_cpu=$(echo "scale=1; $total / $n" | bc)% max_cpu=${max_cpu}% max_rss=$((max_rss/1024))MB" | tee -a "$RESULT"
}
wait_for_batch() { # timeout
  local deadline=$((SECONDS + $1)) pid; pid="$(pid_of)"; local max_cpu=0 max_rss=0
  local before; before="$(metrics 60m | grep -c batch_seconds || true)"
  while [ $SECONDS -lt $deadline ]; do
    read -r cpu rss < <(ps -o %cpu=,rss= -p "$pid" | awk '{print $1, $2}')
    max_cpu=$(echo "if ($cpu > $max_cpu) $cpu else $max_cpu" | bc)
    [ "${rss%.*}" -gt "$max_rss" ] && max_rss="${rss%.*}"
    [ "$(metrics 60m | grep -c batch_seconds || true)" -gt "$before" ] && break
    sleep 2
  done
  echo "  during batch: max_cpu=${max_cpu}% max_rss=$((max_rss/1024))MB" | tee -a "$RESULT"
}

echo "Diet Image performance run $(date)" | tee "$RESULT"
echo "Mac: $(sysctl -n machdep.cpu.brand_string), $(($(sysctl -n hw.memsize)/1073741824)) GB, $(sysctl -n hw.ncpu) cores, macOS $(sw_vers -productVersion)" | tee -a "$RESULT"
pkill -x "Diet Image" 2>/dev/null || true; sleep 1

log "Cold launch"
/usr/bin/open -n "$APP" --args -DietImageDiagnostics YES
sleep 6
APP_PID="$(pid_of)"
{ metrics 1m | grep launch_to_window || true; } | tail -1 | tee -a "$RESULT"
sample "idle after launch (15 s)" 15
echo "  footprint: $(footprint -p "$(pid_of)" 2>/dev/null | grep -E 'phys_footprint:' | head -1 | xargs)" | tee -a "$RESULT"

SETS="ordinary"; [ "$LARGE" -gt 0 ] && SETS="ordinary large"
for set in $SETS; do
  rm -rf "$DATA/$set-run" && cp -Rc "$DATA/$set-src" "$DATA/$set-run"
  BYTES=$(du -sk "$DATA/$set-run" | awk '{print $1}')
  FILES=$(find "$DATA/$set-run" -type f | wc -l | xargs)
  log "Batch: $set ($FILES files, $((BYTES/1024)) MB)"
  echo "batch $set: $FILES files, $((BYTES/1024)) MB" | tee -a "$RESULT"
  /usr/bin/open -a "$APP" "$DATA/$set-run"
  wait_for_batch 3600
  { metrics 60m | grep -E 'scan_and_insert|queue_items|main_thread_max_stall|batch_' || true; } | tail -10 | tee -a "$RESULT"
  sample "idle after $set batch (15 s)" 15
  echo "  footprint: $(footprint -p "$(pid_of)" 2>/dev/null | grep -E 'phys_footprint:' | head -1 | xargs)" | tee -a "$RESULT"
done
log "Results: $RESULT"
