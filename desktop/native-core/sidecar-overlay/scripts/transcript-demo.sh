#!/usr/bin/env bash
# Drives the macOS overlay sidecar through a live-transcript dictation:
# config -> recording (+ levels) -> streaming transcript updates with tentative
# revisions -> processing + final text -> idle (pasted).
#
# Usage:
#   scripts/transcript-demo.sh [--appearance light|dark|system] [--hands-free]
#                              [--elapsed-offset SECONDS] [--hold SECONDS]
#                              [--speed FACTOR] [--ending idle|error|noSpeech]
#                              [--no-build] [--emit-only]
#
#   --elapsed-offset  start the recording clock later (e.g. 8 shows the 10 s timer soon)
#   --hold            seconds to keep the final text on screen during processing
#   --speed           >1 plays faster, <1 slower
#   --ending          what happens after processing (default idle = pasted)
#   --emit-only       print the JSON stream to stdout instead of launching the overlay
set -euo pipefail

APPEARANCE="system"
HANDS_FREE="false"
ELAPSED_OFFSET=0
HOLD=1.4
SPEED=1
ENDING="idle"
BUILD=1
EMIT_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --appearance) APPEARANCE="$2"; shift 2 ;;
    --hands-free) HANDS_FREE="true"; shift ;;
    --elapsed-offset) ELAPSED_OFFSET="$2"; shift 2 ;;
    --hold) HOLD="$2"; shift 2 ;;
    --speed) SPEED="$2"; shift 2 ;;
    --ending) ENDING="$2"; shift 2 ;;
    --no-build) BUILD=0; shift ;;
    --emit-only) EMIT_ONLY=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ELAPSED_MS=$(awk "BEGIN { printf \"%d\", $ELAPSED_OFFSET * 1000 }")

# "wrong>right" = the model first guesses `wrong`, then revises it.
# "partial>full" where full starts with partial = subword streaming growth.
WORDS=(
  Hey team, quick update on the launch.
  The "knew>new" "onboa>onboarding" flow is ready for review, and I think we can
  ship it on Thursday if design signs off.
  Let me know if anything looks "of>off" before then, and I will
  send the release notes to everyone tomorrow "mourning>morning."
)

elapsed() {
  printf '%d.%03d' $((ELAPSED_MS / 1000)) $((ELAPSED_MS % 1000))
}

emit_transcript() {
  # $1 committed, $2 tentative
  echo "{\"type\":\"transcript\",\"committed\":\"$1\",\"tentative\":\"$2\"}"
}

join_words() {
  local out="" w
  for w in "$@"; do out="$out${out:+ }$w"; done
  printf '%s' "$out"
}

run() {
  echo "{\"type\":\"config\",\"appearanceMode\":\"$APPEARANCE\",\"gradientEnabled\":true,\"alwaysVisible\":true}"
  pause 700 live
  echo '{"type":"state","state":"pending","elapsed":0}'
  pause 250 live
  echo "{\"type\":\"state\",\"state\":\"recording\",\"handsFree\":$HANDS_FREE,\"paused\":false,\"elapsed\":$(elapsed)}"
  emit_transcript "" ""
  pause 900 live

  local committed="" tentative=() token wrong right last tail
  for token in "${WORDS[@]}"; do
    if [[ "$token" == *">"* ]]; then
      wrong="${token%%>*}"
      right="${token#*>}"
      tentative+=("$wrong")
      tail=" $(join_words "${tentative[@]}")"; [ -z "$committed" ] && tail="${tail# }"
      emit_transcript "$committed" "$tail"
      pause $((180 + RANDOM % 120)) live
      last=$((${#tentative[@]} - 1))
      tentative[$last]="$right"
    else
      tentative+=("$token")
    fi

    # The model commits the oldest words once the tentative tail gets long.
    while [ "${#tentative[@]}" -gt 3 ]; do
      committed="$committed${committed:+ }${tentative[0]}"
      tentative=("${tentative[@]:1}")
    done

    tail=" $(join_words "${tentative[@]}")"; [ -z "$committed" ] && tail="${tail# }"
    emit_transcript "$committed" "$tail"
    pause $((160 + RANDOM % 220)) live
  done

  pause 500 live
  local final
  final="$committed${committed:+ }$(join_words "${tentative[@]}")"
  emit_transcript "$final" ""
  echo '{"type":"state","state":"processing","elapsed":0}'
  pause "$(awk "BEGIN { printf \"%d\", $HOLD * 1000 }")" live

  case "$ENDING" in
    error) echo '{"type":"error","message":"Transcription failed"}'; pause 2800 live ;;
    noSpeech) echo '{"type":"state","state":"noSpeech","elapsed":0}'; pause 1200 live
              echo '{"type":"state","state":"idle","elapsed":0}' ;;
    *) echo '{"type":"state","state":"idle","elapsed":0}' ;;
  esac
  pause 1600 live
}

launch
