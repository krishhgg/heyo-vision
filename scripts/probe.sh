#!/bin/bash
# Runs the app's probe mode through `open`, tells the person each step, marks the step in the log
# and prints the summary at the end.
#
#   scripts/probe.sh [--app PATH]
#
# The log goes to .local/probe/. docs/decisions.md says what the probe measures, and
# docs/privacy.md says what the log holds.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NAME=$(sed -n 's/^APP_DISPLAY_NAME *= *//p' "$ROOT/Config/Product.xcconfig")
APP="$ROOT/build/Build/Products/Debug/$NAME.app"
while [ $# -gt 0 ]; do
  case $1 in
    --app)
      [ $# -ge 2 ] || { echo "--app needs a path" >&2; exit 2; }
      APP=$2
      shift
      ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
  shift
done
PLIST="$APP/Contents/Info.plist"
[ -f "$PLIST" ] || { echo "no app at $APP. README.md says how to build it." >&2; exit 2; }
APP=$(cd "$APP" && pwd)
EXEC="$APP/Contents/MacOS/$(plutil -extract CFBundleExecutable raw "$PLIST")"
BUNDLE_ID=$(plutil -extract CFBundleIdentifier raw "$PLIST")
[ -t 0 ] || { echo "the probe asks the person to act, so it needs a terminal" >&2; exit 2; }

# The probe shares the verify runs' lock, because both use the camera and the bundle identifier.
exec 9>"/tmp/$BUNDLE_ID.verify.lock"
lockf -s -t 0 9 || { echo "a verify or probe run holds the lock" >&2; exit 2; }

mkdir -p "$ROOT/.local/probe"
LOG="$ROOT/.local/probe/$(date +%Y%m%d-%H%M%S).log"
(umask 077 && : >"$LOG")
PID=

# Prints the pid of the process whose command line is exactly $1, waiting up to 10 seconds.
find_pid() {
  local pid command
  for _ in $(seq 100); do
    while read -r pid command; do
      if [ "$command" = "$1" ]; then
        echo "$pid"
        return 0
      fi
    done < <(ps -axww -o pid=,command=)
    sleep 0.1
  done
  echo "cannot find the probe's process" >&2
  return 2
}

# Starts a probe with the extra arguments in $@ and waits up to 10 minutes for its watch phase.
start_probe() {
  local args=(--probe "$LOG" "$@") watching
  watching=$(grep -c ' phase watch$' "$LOG" || true)
  open -n -g "$APP" --args "${args[@]}" 9>&- || { echo "open failed" >&2; exit 2; }
  PID=$(find_pid "$EXEC ${args[*]}") || exit 2
  for _ in $(seq 600); do
    [ "$(grep -c ' phase watch$' "$LOG" || true)" -le "$watching" ] || return 0
    kill -0 "$PID" 2>/dev/null || { echo "the probe quit before its watch phase" >&2; exit 2; }
    sleep 1
  done
  echo "the probe did not reach its watch phase within 10 minutes" >&2
  exit 2
}

stop_probe() {
  [ -n "$PID" ] || return 0
  kill -TERM "$PID" 2>/dev/null || true
  for _ in $(seq 50); do
    kill -0 "$PID" 2>/dev/null || return 0
    sleep 0.1
  done
}
trap stop_probe EXIT

# Tells the person what to do in step $1. The script never changes a setting itself.
instructions() {
  case $1 in
    lock) echo "Lock the screen with Control-Command-Q, wait about 10 seconds, then unlock it." ;;
    switch)
      echo "Switch to another user account with fast user switching, wait about 10 seconds, then"
      echo "switch back. Skip this step if the Mac has one account." ;;
    sleep)
      echo "Choose Apple menu, Sleep. Leave the Mac asleep for at least 20 minutes, so that a dark"
      echo "wake can happen, then wake and unlock it." ;;
    revoke-*)
      local pane
      case ${1#revoke-} in
        camera) pane=Camera ;;
        screenRecording) pane="Screen Recording" ;;
        accessibility) pane=Accessibility ;;
        inputMonitoring) pane="Input Monitoring" ;;
      esac
      echo "In System Settings, Privacy and Security, $pane, turn off $NAME. If macOS offers to"
      echo "quit the app, choose Later. The probe then watches for 20 seconds."
      if [ "$1" = revoke-inputMonitoring ]; then echo "Press Shift a few times during them."; fi
      ;;
  esac
}

echo "Before you start, grant Camera, Screen Recording, Accessibility and Input Monitoring to"
echo "$NAME. scripts/verify.sh passes when they are all granted."
read -r -p "Press Return to start the probe. " _
echo "The probe measures clocks, session reads and timer ticks for about 5 minutes. Keep the Mac"
echo "awake and unlocked, and leave it without heavy work until the steps start."
echo "Log: $LOG"
START=$(date '+%Y-%m-%d %H:%M:%S')
start_probe
echo "The probe now watches the capabilities. Keep something moving on screen, such as a video,"
echo "and press Shift now and then, until the last step ends. The camera light stays on while the"
echo "probe uses the camera."

for step in lock switch sleep revoke-camera revoke-screenRecording revoke-accessibility \
  revoke-inputMonitoring; do
  echo
  echo "Step $step."
  instructions "$step"
  read -r -p "Press Return to start the step, or type s and Return to skip it. " answer
  [ "$answer" != s ] || continue
  if ! kill -0 "$PID" 2>/dev/null; then
    echo "The probe quit, so the script starts it again and waits for its watch phase."
    start_probe --watch-only
  fi
  "$EXEC" --mark "$LOG" --name "$step" 9>&-
  case $step in
    revoke-*)
      read -r -p "Press Return once the setting is off. " _
      sleep 20
      ;;
    *) read -r -p "Press Return when the step is done. " _ ;;
  esac
  kill -0 "$PID" 2>/dev/null || echo "The probe quit during step $step."
done

stop_probe
PID=
echo
echo "Turn Camera, Screen Recording, Accessibility and Input Monitoring back on for $NAME."
echo
echo "Summary of $LOG, with times from the probe's start at $START:"
"$EXEC" --summarize "$LOG"
echo
echo "Dark wakes since the start, from pmset:"
pmset -g log | awk -v start="$START" '$1 " " $2 >= start && /DarkWake/' | cut -c1-120 |
  tail -n 20 | grep . || echo "none"
