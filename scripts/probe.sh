#!/bin/bash
# Runs the app's probe mode through `open`, tells the person each step, marks the step in the log
# and prints the summary at the end.
#
#   scripts/probe.sh [--app PATH]
#
# The log goes to .local/probe/. docs/decisions.md says what the probe measures, and
# docs/privacy.md says what the log holds.
set -euo pipefail

ROOT=$(cd -P "$(dirname "$0")/.." && pwd)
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
# The lock file lives in the user's own temporary folder and is opened for appending.
LOCKS=$(getconf DARWIN_USER_TEMP_DIR) && [ -d "$LOCKS" ] \
  || { echo "cannot find the user's temporary folder" >&2; exit 2; }
exec 9>>"${LOCKS%/}/$BUNDLE_ID.verify.lock"
lockf -s -t 0 9 || { echo "a verify or probe run holds the lock" >&2; exit 2; }

# The log goes beneath .local/probe/, which git ignores. The folder must not lead elsewhere
# through a symlink, and the app refuses a log anywhere else.
PROBE=$ROOT/.local/probe
mkdir -p "$PROBE" || { echo "cannot make $PROBE" >&2; exit 2; }
[ "$(cd -P "$PROBE" && pwd)" = "$PROBE" ] || { echo "$PROBE leads elsewhere" >&2; exit 2; }
# mktemp makes a new file with a name nothing has, so it never truncates an entry that exists,
# such as a hard link to a file elsewhere.
LOG=$(mktemp "$PROBE/$(date +%Y%m%d-%H%M%S)-XXXXXX") ||
  { echo "cannot make a log in $PROBE" >&2; exit 2; }
PID=
LAUNCH=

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

# Counts the watch phases in the log. Only a line that ends in a newline counts, because a
# writer that quit can leave an unfinished one, which the next writer repairs.
watch_count() {
  local line count=0
  while IFS= read -r line; do
    case $line in *' phase watch') count=$((count + 1)) ;; esac
  done <"$LOG"
  echo "$count"
}

# Starts a probe with the extra arguments in $@ and waits up to 10 minutes for its watch phase.
# The pid of a probe that quit is cleared first, so that an interrupt before the new pid is known
# finds the new probe by its command line.
start_probe() {
  local args=(--probe "$LOG" "$@") watching
  watching=$(watch_count)
  PID=
  LAUNCH="$EXEC ${args[*]}"
  open -n -g "$APP" --args "${args[@]}" 9>&- || { LAUNCH=; echo "open failed" >&2; exit 2; }
  PID=$(find_pid "$LAUNCH") || exit 2
  for _ in $(seq 600); do
    [ "$(watch_count)" -le "$watching" ] || return 0
    kill -0 "$PID" 2>/dev/null || { echo "the probe quit before its watch phase" >&2; exit 2; }
    sleep 1
  done
  echo "the probe did not reach its watch phase within 10 minutes" >&2
  exit 2
}

# Stops the probe and waits until it is gone, with SIGKILL when SIGTERM has not ended it within 5
# seconds. LAUNCH holds the probe's command line from just before `open`, so a probe whose pid is
# not known yet is found by it.
stop_probe() {
  if [ -z "$PID" ] && [ -n "$LAUNCH" ]; then
    PID=$(find_pid "$LAUNCH" 2>/dev/null) || true
  fi
  LAUNCH=
  [ -n "$PID" ] || return 0
  local signal
  for signal in TERM KILL; do
    kill -"$signal" "$PID" 2>/dev/null || true
    for _ in $(seq 50); do
      kill -0 "$PID" 2>/dev/null || { PID=; return 0; }
      sleep 0.1
    done
  done
  echo "cannot stop the probe with pid $PID" >&2
  return 2
}

# On any exit, and on INT and TERM, the probe stops before the lock goes with the shell.
cleanup() {
  local status=$?
  stop_probe || status=2
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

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
      echo "Open System Settings, Privacy and Security, $pane, and find $NAME there, but leave"
      echo "it on. The script marks the start of the step before it asks you to turn it off."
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
      # Deliveries between the mark and the confirmation count apart from the step's window,
      # because the setting changed somewhere in between.
      echo "Now turn off $NAME. If macOS offers to quit the app, choose Later."
      read -r -p "Press Return once the setting is off. " _
      "$EXEC" --mark "$LOG" --name "$step" --confirmed 9>&-
      echo "The probe now watches for 20 seconds."
      if [ "$step" = revoke-inputMonitoring ]; then echo "Press Shift a few times during them."; fi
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
  grep . || echo "none"
