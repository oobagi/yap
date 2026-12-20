# Shared helpers for the overlay demo scripts. Source it after parsing
# arguments: it reads SPEED, BUILD and EMIT_ONLY, and expects a `run` function
# that prints the JSON message stream.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

# Deterministic pacing so runs (and screenshots) are repeatable.
RANDOM=7
ELAPSED_MS=0
STEP_SLEEP=$(awk "BEGIN { printf \"%.3f\", 0.05 / $SPEED }")

# One audio levels message. Pure bash (no subshells) so pacing stays close to
# real time.
levels() {
  local bars="" i v base
  base=$((RANDOM % 55 + 25))
  for i in 0 1 2 3 4 5 6 7 8 9 10; do
    v=$((base + RANDOM % 30 - 15))
    [ "$v" -lt 10 ] && v=10
    [ "$v" -gt 99 ] && v=99
    bars="$bars${bars:+,}0.$v"
  done
  echo "{\"type\":\"levels\",\"level\":0.$base,\"bars\":[$bars],\"elapsed\":$((ELAPSED_MS / 1000)).$((ELAPSED_MS % 1000 / 100))}"
}

# Waits `ms` of demo time (real time is scaled by --speed); with "live" as $2,
# streams audio levels every 50 ms like the core does.
pause() {
  local ms=$1
  while [ "$ms" -gt 0 ]; do
    sleep "$STEP_SLEEP"
    ms=$((ms - 50))
    ELAPSED_MS=$((ELAPSED_MS + 50))
    [ "${2:-}" = "live" ] && levels
  done
  return 0
}

# Prints the stream (--emit-only) or pipes it into a freshly built debug
# overlay. With "events" as $1 the overlay's own stdout events go to stderr;
# otherwise they are dropped.
launch() {
  if [ "$EMIT_ONLY" = 1 ]; then
    run
    return 0
  fi
  if [ "$BUILD" = 1 ]; then
    (cd "$PKG_DIR" && swift build --product yap-overlay >/dev/null)
  fi
  local bin="$PKG_DIR/.build/debug/yap-overlay"
  if [ "${1:-}" = "events" ]; then
    run | "$bin" >&2
  else
    run | "$bin" >/dev/null
  fi
}
