#!/bin/bash
# Runs the app's verify mode through `open` and checks the evidence it writes.
#
#   scripts/verify.sh [--no-camera] [--app PATH]             one run that expects every grant
#   scripts/verify.sh --scenario [--no-camera] [--app PATH]  the steps of the section 0 pass check
#   scripts/verify.sh --fixture [--app PATH]                 every step with fake capabilities
#
# --no-camera is for a Mac without a camera. Exits 0 when every run passes, 1 when one fails, 2
# when a run cannot happen and 3 when one is inconclusive. docs/decisions.md says how the script
# watches the app's network contact and what that can miss.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NAME=$(sed -n 's/^APP_DISPLAY_NAME *= *//p' "$ROOT/Config/Product.xcconfig")
APP="$ROOT/build/Build/Products/Debug/$NAME.app"
MODE=single
NO_CAMERA=
while [ $# -gt 0 ]; do
  case $1 in
    --scenario | --fixture) MODE=${1#--} ;;
    --no-camera) NO_CAMERA=--no-camera ;;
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
command -v lsof >/dev/null || { echo "verify needs lsof to watch the app's sockets" >&2; exit 2; }

# One run at a time, because the Mac has one camera and the app one bundle identifier. The kernel
# drops the lock when this shell exits, however it exits.
exec 9>"/tmp/$BUNDLE_ID.verify.lock"
if ! lockf -s -t 0 9; then
  echo "waiting for another verify run to finish" >&2
  lockf -s -t 300 9 || { echo "another verify run still holds the lock" >&2; exit 2; }
fi
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Build identifiers, read from outside the app.
SIGNING=$(codesign -dvvv "$APP" 2>&1) || { echo "cannot read the app's signature" >&2; exit 2; }
CDHASH=$(sed -n 's/^CDHash=//p' <<<"$SIGNING")
TEAM=$(sed -n 's/^TeamIdentifier=//p' <<<"$SIGNING")
if grep -qx 'Signature=adhoc' <<<"$SIGNING"; then TEAM=adhoc; fi
COMMIT=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)
if [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then COMMIT=$COMMIT-dirty; fi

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
  echo "cannot find the app's process, so its network contact is unknown" >&2
  return 2
}

# Lists the internet sockets of process $1 every 0.1 s until it exits, and appends to file $2 the
# address of each: the remote end of a connected socket, or the local end of one without a peer,
# which can still send. Fails if the process is gone or file $3, the evidence, exists at the first
# look.
watch_sockets() {
  local start=$SECONDS looks=0
  : >"$2"
  [[ $1 =~ ^[0-9]+$ ]] || { echo "no pid to watch" >&2; return 2; }
  while kill -0 "$1" 2>/dev/null; do
    if [ "$looks" -eq 0 ] && [ -e "$3" ]; then
      echo "the app finished before the first look at its sockets" >&2
      return 2
    fi
    lsof -nP -a -p "$1" -i -F n 2>/dev/null | sed -n -e 's/^n.*->//p' -e t -e 's/^n//p' >>"$2" ||
      true
    looks=$((looks + 1))
    if [ $((SECONDS - start)) -gt 90 ]; then
      kill "$1" 2>/dev/null || true
      echo "the app did not quit within 90 seconds" >&2
      return 2
    fi
    sleep 0.1
  done
  [ "$looks" -gt 0 ] || { echo "the app quit before the first look at its sockets" >&2; return 2; }
  echo "  looked at the app's sockets $looks times"
}

# Starts a fresh app process for step $1 through `open`, watches it, and evaluates its evidence.
# $2 names a fixture, or is empty for the real capabilities.
run_step() {
  local step=$1 fixture=$2 dir pid
  local args=()
  if [ -n "$fixture" ]; then
    dir=$WORK/$fixture
    mkdir "$dir"
  else
    mkdir -p "$ROOT/.local/verify"
    dir=$(mktemp -d "$ROOT/.local/verify/$(date +%Y%m%d-%H%M%S)-$step-XXXX")
  fi
  args=(--verify "$dir/evidence.json")
  if [ -n "$fixture" ]; then args+=(--fixture "$fixture"); fi
  if [ "$step" = screenLock ]; then args+=(--screen-lock); fi
  open -n -g "$APP" --args "${args[@]}" || { echo "open failed" >&2; return 2; }
  pid=$(find_pid "$EXEC ${args[*]}") || return 2
  watch_sockets "$pid" "$dir/hosts.txt" "$dir/evidence.json" || return $?
  [ -s "$dir/evidence.json" ] || { echo "$step: the app wrote no evidence" >&2; return 1; }
  "$EXEC" --evaluate "$dir/evidence.json" --hosts "$dir/hosts.txt" --step "$step" $NO_CAMERA \
    --commit "$COMMIT" --cdhash "${CDHASH:-unknown}" --signature "${TEAM:-unknown}"
  local status=$?
  if [ -z "$fixture" ]; then echo "  evidence: $dir/evidence.json"; fi
  return "$status"
}

# Keeps the worst of the statuses seen so far in WORST: 2, then 1, then 3, then 0.
WORST=0
keep() {
  case "$WORST:$1" in
    2:* | *:0 | 1:3) ;;
    *) WORST=$1 ;;
  esac
}

# Tells the person what to change for step $1. The script never changes a setting itself.
instructions() {
  local camera="Camera, " off="Camera and Accessibility"
  if [ -n "$NO_CAMERA" ]; then camera='' off=Accessibility; fi
  case $1 in
    granted)
      echo "Grant ${camera}Screen Recording, Accessibility and Input Monitoring to $NAME, from"
      echo "its Permissions window or in System Settings, Privacy and Security." ;;
    screenLock)
      echo "After you press Return, lock the screen with Control-Command-Q within 10 seconds."
      echo "Unlock it after about 5 seconds." ;;
    denial)
      echo "Run: tccutil reset ListenEvent $BUNDLE_ID"
      echo "Then open $NAME, choose Permissions, press Ask macOS next to Input Monitoring and"
      echo "refuse in the dialog that macOS shows." ;;
    partial) echo "Turn Input Monitoring back on for $NAME, then turn off $off." ;;
    revocation) echo "Turn $off back on, then turn off Screen Recording." ;;
  esac
}

# Shows that watch_sockets records a contact: a local client connects to a local listener, and the
# granted fixture's evidence must fail with what the watcher saw.
check_watcher() {
  local port=$((40000 + RANDOM % 20000)) listener client status=0
  # The helpers close the lock's descriptor, so that none of them holds the lock after the script.
  nc -l 127.0.0.1 "$port" < <(sleep 5 9>&-) >/dev/null 9>&- &
  listener=$!
  sleep 0.3
  nc 127.0.0.1 "$port" < <(sleep 1 9>&-) >/dev/null 9>&- &
  client=$!
  watch_sockets "$client" "$WORK/contact.txt" "$WORK/none" >/dev/null || status=$?
  kill "$listener" 2>/dev/null || true
  wait "$listener" "$client" 2>/dev/null || true
  if [ "$status" -ne 0 ] || ! grep -qx "127.0.0.1:$port" "$WORK/contact.txt"; then
    echo "watcher: missed a local contact" >&2
    return 1
  fi
  cp "$WORK/granted/evidence.json" "$WORK/contact.json"
  "$EXEC" --evaluate "$WORK/contact.json" --hosts "$WORK/contact.txt" --step granted \
    >/dev/null && status=0 || status=$?
  [ "$status" -eq 1 ] || { echo "watcher: a contact did not fail the run" >&2; return 1; }
  echo "watcher: saw a local contact with 127.0.0.1:$port, and it failed the run"
}

case $MODE in
  single)
    run_step granted "" || keep $?
    ;;
  fixture)
    for step in granted screenLock denial partial revocation; do
      run_step "$step" "$step" || keep $?
    done
    status=0
    run_step granted broken || status=$?
    if [ "$status" -eq 1 ]; then
      echo "broken: failed, as it must"
    else
      echo "broken: exit status $status where a fail was due" >&2
      keep 1
    fi
    check_watcher || keep 1
    ;;
  scenario)
    [ -t 0 ] || { echo "the scenario asks questions, so it needs a terminal" >&2; exit 2; }
    for step in granted screenLock denial partial revocation; do
      while true; do
        echo
        echo "Step $step."
        instructions "$step"
        read -r -p "Press Return to start the run. " _
        status=0
        run_step "$step" "" || status=$?
        [ "$status" -ne 0 ] || break
        read -r -p "Run this step again after changing the setting? [y/N] " again
        [ "$again" = y ] || { keep "$status"; break; }
      done
    done
    echo
    echo "Turn Screen Recording back on for $NAME."
    ;;
esac
echo "verify: exit status $WORST"
exit "$WORST"
