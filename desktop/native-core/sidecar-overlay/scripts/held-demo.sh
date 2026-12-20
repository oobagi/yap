#!/usr/bin/env bash
# Drives the macOS overlay sidecar through "Drag to place": several dictations
# whose final text is held as a card above the pill instead of being pasted,
# so the pile, its hover fan and drag-out can be tried by hand.
#
# Each dictation: recording (+ levels, live transcript) -> processing ->
# held -> idle. Afterwards the overlay stays up so the cards can be hovered,
# dragged into a text field, flicked down or closed.
#
# Usage:
#   scripts/held-demo.sh [--appearance light|dark|system] [--count N]
#                        [--speed FACTOR] [--linger SECONDS] [--record-again]
#                        [--hidden-pill] [--raw-live] [--paste-config] [--pop N]
#                        [--long] [--expand INDEX] [--scroll POINTS]
#                        [--no-build] [--emit-only]
#
#   --count         how many dictations to hold (default 4)
#   --linger        seconds to keep the overlay up at the end (default 60)
#   --record-again  after the pile is built, start one more recording and stay
#                   in it, to see the pile tuck out of the live card's way
#   --hidden-pill   run with the always-visible pill off (overlay must stay up
#                   while cards are held)
#   --raw-live      speak the live transcript lowercase and unpunctuated, so the
#                   held (formatted) text differs from what the live card showed
#   --paste-config  send holdForDrag false in the config: the live card then
#                   fades out when recording stops, as in paste mode
#   --pop           once the pile is built, send N heldPop messages (the paste
#                   shortcut), one every 1.5 s; one more than the pile holds
#                   shows the empty-pile shake. The overlay answers each with
#                   a held_paste event on stdout
#   --long          make the last dictation a long one (more than a card shows
#                   even when opened, so it scrolls)
#   --expand        once the pile is built, open the card INDEX places from the
#                   newest (0), as a click on it would; closes again 2 s before
#                   the overlay goes away
#   --scroll        with --expand, scroll the opened card's text by POINTS
#   --speed         >1 plays faster, <1 slower
#   --emit-only     print the JSON stream to stdout instead of launching the overlay
set -euo pipefail

APPEARANCE="system"
COUNT=4
SPEED=1
LINGER=60
RECORD_AGAIN=0
ALWAYS_VISIBLE="true"
HOLD_CONFIG="true"
RAW_LIVE=0
POP=0
LONG=0
EXPAND=""
SCROLL=0
BUILD=1
EMIT_ONLY=0

while [ $# -gt 0 ]; do
  case "$1" in
    --appearance) APPEARANCE="$2"; shift 2 ;;
    --count) COUNT="$2"; shift 2 ;;
    --speed) SPEED="$2"; shift 2 ;;
    --linger) LINGER="$2"; shift 2 ;;
    --record-again) RECORD_AGAIN=1; shift ;;
    --hidden-pill) ALWAYS_VISIBLE="false"; shift ;;
    --raw-live) RAW_LIVE=1; shift ;;
    --paste-config) HOLD_CONFIG="false"; shift ;;
    --pop) POP="$2"; shift 2 ;;
    --long) LONG=1; shift ;;
    --expand) EXPAND="$2"; shift 2 ;;
    --scroll) SCROLL="$2"; shift 2 ;;
    --no-build) BUILD=0; shift ;;
    --emit-only) EMIT_ONLY=1; shift ;;
    -h|--help) sed -n '2,38p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TEXTS=(
  "Sounds good, see you at three."
  "Can you send me the latest build before the review? I want to try the new onboarding flow on a clean install and write up anything that feels off."
  "Remind me to renew the domain on Friday."
  "Hey team, quick update on the launch. The new onboarding flow is ready for review, and I think we can ship it on Thursday if design signs off."
  "Yes."
  "Let's move the standup to ten thirty tomorrow so everyone can make it."
)

LONG_TEXT="Okay, here is where I landed after going through the feedback. The onboarding flow is in good shape, but the permissions step still asks for too much at once, so I want to split it into two screens and only ask for accessibility when someone first tries to paste. The settings page needs a pass on spacing, and the model picker should remember the last choice instead of resetting every launch. For the release, let's cut a build on Wednesday, give it a day with the team, and ship Thursday afternoon if nothing serious comes up. I will write up the notes tonight and send them around so everyone can add comments before standup."

# Speaks $1 word by word as a live transcript and leaves the recording open.
record() {
  local text="$1" said="" word
  if [ "$RAW_LIVE" = 1 ]; then
    text="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | tr -d '.,?')"
  fi
  ELAPSED_MS=0
  echo '{"type":"state","state":"pending","elapsed":0}'
  pause 200 live
  echo '{"type":"state","state":"recording","handsFree":false,"paused":false,"elapsed":0}'
  pause 350 live
  for word in $text; do
    echo "{\"type\":\"transcript\",\"committed\":\"$said\",\"tentative\":\"${said:+ }$word\"}"
    said="$said${said:+ }$word"
    pause $((90 + RANDOM % 90)) live
  done
  echo "{\"type\":\"transcript\",\"committed\":\"$said\",\"tentative\":\"\"}"
}

dictate() {
  record "$1"
  pause 300 live
  echo '{"type":"state","state":"processing","elapsed":0}'
  pause 700
  # What yap-core sends with holdForDrag on: the text, then idle.
  echo "{\"type\":\"held\",\"text\":\"$1\"}"
  echo '{"type":"state","state":"idle","elapsed":0}'
  pause 1300
}

run() {
  echo "{\"type\":\"config\",\"appearanceMode\":\"$APPEARANCE\",\"gradientEnabled\":true,\"alwaysVisible\":$ALWAYS_VISIBLE,\"holdForDrag\":$HOLD_CONFIG}"
  pause 600
  local i
  for ((i = 0; i < COUNT; i++)); do
    if [ "$LONG" = 1 ] && [ "$i" = $((COUNT - 1)) ]; then
      dictate "$LONG_TEXT"
    else
      dictate "${TEXTS[$((i % ${#TEXTS[@]}))]}"
    fi
  done
  for ((i = 0; i < POP; i++)); do
    pause 1500
    echo '{"type":"heldPop"}'
  done
  if [ "$RECORD_AGAIN" = 1 ]; then
    pause 1500
    record "And one more thought while those are waiting, the pile should step aside for this."
    pause "$(awk "BEGIN { printf \"%d\", $LINGER * 1000 }")" live
  else
    # Stay quiet (no levels) so the overlay sits idle with the pile.
    if [ -n "$EXPAND" ]; then
      sleep 1
      echo "{\"type\":\"heldExpand\",\"index\":$EXPAND,\"offset\":$SCROLL}"
      sleep "$(awk "BEGIN { v = $LINGER - 3; print (v > 0 ? v : 0) }")"
      echo '{"type":"heldExpand"}'
      sleep 2
    else
      sleep "$LINGER"
    fi
  fi
}

# The overlay's own events (held_paste, held_dropped, held_discarded) go to
# stderr so they can be watched; set YAP_DEMO_EVENTS=0 to hide them.
if [ "${YAP_DEMO_EVENTS:-1}" = 1 ]; then
  launch events
else
  launch
fi
