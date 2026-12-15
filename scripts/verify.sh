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

ROOT=$(cd -P "$(dirname "$0")/.." && pwd)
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
# The command that lists a process's files. Only the fixture's lsof check replaces it.
LSOF=lsof
command -v uuidgen >/dev/null || { echo "verify needs uuidgen to name each run" >&2; exit 2; }

# Evidence and work files go beneath .local/verify/, which git ignores. The folder must not lead
# elsewhere through a symlink, and the app refuses any path outside it.
VERIFY=$ROOT/.local/verify
mkdir -p "$VERIFY" || { echo "cannot make $VERIFY" >&2; exit 2; }
[ "$(cd -P "$VERIFY" && pwd)" = "$VERIFY" ] || { echo "$VERIFY leads elsewhere" >&2; exit 2; }

# One run at a time, because the Mac has one camera and the app one bundle identifier. The lock
# file lives in the user's own temporary folder, which every checkout shares and no other user
# can write to, and it is opened for appending, so opening it never empties a file. The kernel
# drops the lock when this shell exits, however it exits.
LOCKS=$(getconf DARWIN_USER_TEMP_DIR) && [ -d "$LOCKS" ] \
  || { echo "cannot find the user's temporary folder" >&2; exit 2; }
exec 9>>"${LOCKS%/}/$BUNDLE_ID.verify.lock"
if ! lockf -s -t 0 9; then
  echo "waiting for another verify run to finish" >&2
  lockf -s -t 300 9 || { echo "another verify run still holds the lock" >&2; exit 2; }
fi
WORK=
APP_PID=
LAUNCH=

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

# Stops the app that run_step started, if it still runs, and waits until it is gone. LAUNCH holds
# the app's command line from just before `open`, so an app whose pid is not known yet is found
# by it. The run identifier in the line makes it unique to this run.
stop_app() {
  if [ -z "$APP_PID" ] && [ -n "$LAUNCH" ]; then
    APP_PID=$(find_pid "$LAUNCH" 2>/dev/null) || true
  fi
  LAUNCH=
  [ -n "$APP_PID" ] || return 0
  local signal
  for signal in TERM KILL; do
    kill -"$signal" "$APP_PID" 2>/dev/null || true
    for _ in $(seq 50); do
      kill -0 "$APP_PID" 2>/dev/null || { APP_PID=; return 0; }
      sleep 0.1
    done
  done
  echo "cannot stop the app with pid $APP_PID" >&2
  return 2
}

# On any exit, and on INT and TERM, the app goes first, then the work folder. The lock goes last,
# when the shell exits.
cleanup() {
  local status=$?
  stop_app || status=2
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
WORK=$(mktemp -d "$VERIFY/work-XXXXXX") || { echo "cannot make a folder in $VERIFY" >&2; exit 2; }

# Looks once at the open files of process $1, leaving out mapped program files, and prints the
# address of each internet socket: the remote end of a connected socket, or the local end of one
# without a peer, which can still send. Every process has a working folder, so a look that lists
# no file at all did not work, and a look in which lsof fails may have missed a socket. After
# either, returns 1 when the process has exited, and 2 when it is alive. lsof's own messages go
# to standard error.
look_at_sockets() {
  local files status=0 state
  files=$("$LSOF" -nP -a -p "$1" -d '^txt' -F ftn) || status=$?
  awk '/^f/ { inet = 0 } /^tIPv[46]$/ { inet = 1 }
    inet && /^n/ { name = substr($0, 2); sub(/.*->/, "", name); print name }' <<<"$files"
  if [ "$status" -ne 0 ] || ! grep -q '^f' <<<"$files"; then
    state=$(ps -o stat= -p "$1") || return 1
    [[ $state != Z* ]] || return 1
    echo "lsof exited with status $status and may not have listed every file of pid $1," \
      "so its network contact is unknown" >&2
    return 2
  fi
}

# Lists the internet sockets of process $1 every 0.1 s until it exits, and appends the address of
# each to file $2. Fails if the process is gone, if a look does not work while it is alive, or if
# file $3, the evidence, already holds anything at the first look.
watch_sockets() {
  local start=$SECONDS looks=0 status
  : >"$2" || return 2
  [[ $1 =~ ^[0-9]+$ ]] || { echo "no pid to watch" >&2; return 2; }
  while kill -0 "$1" 2>/dev/null; do
    if [ "$looks" -eq 0 ] && [ -s "$3" ]; then
      echo "the app finished before the first look at its sockets" >&2
      return 2
    fi
    status=0
    look_at_sockets "$1" >>"$2" || status=$?
    [ "$status" -ne 1 ] || break
    [ "$status" -eq 0 ] || return 2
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
# $2 names a fixture, or is empty for the real capabilities. Each run gets a new identifier, which
# the evidence must name. A fixture run keeps the evidence as the app wrote it in written.json.
run_step() {
  local step=$1 fixture=$2 dir run status=0
  local args=()
  if [ -n "$fixture" ]; then
    dir=$WORK/$fixture
    mkdir "$dir" || { echo "cannot make $dir" >&2; return 2; }
  else
    dir=$(mktemp -d "$VERIFY/$(date +%Y%m%d-%H%M%S)-$step-XXXX") ||
      { echo "cannot make a folder in $VERIFY" >&2; return 2; }
  fi
  run=$(uuidgen) || { echo "cannot make a run identifier" >&2; return 2; }
  echo "$run" >"$dir/run" || return 2
  args=(--verify "$dir/evidence.json" --run "$run")
  if [ -n "$fixture" ]; then args+=(--fixture "$fixture"); fi
  if [ "$step" = screenLock ]; then args+=(--screen-lock); fi
  LAUNCH="$EXEC ${args[*]}"
  open -n -g "$APP" --args "${args[@]}" || { LAUNCH=; echo "open failed" >&2; return 2; }
  APP_PID=$(find_pid "$LAUNCH") || { stop_app; return 2; }
  watch_sockets "$APP_PID" "$dir/hosts.txt" "$dir/evidence.json" || status=$?
  stop_app || status=2
  [ "$status" -eq 0 ] || return "$status"
  [ -s "$dir/evidence.json" ] || { echo "$step: the app wrote no evidence" >&2; return 2; }
  if [ -n "$fixture" ]; then cp "$dir/evidence.json" "$dir/written.json" || return 2; fi
  "$EXEC" --evaluate "$dir/evidence.json" --hosts "$dir/hosts.txt" --run "$run" --step "$step" \
    $NO_CAMERA --commit "$COMMIT" --cdhash "${CDHASH:-unknown}" --signature "${TEAM:-unknown}" ||
    status=$?
  if [ -z "$fixture" ]; then echo "  evidence: $dir/evidence.json"; fi
  return "$status"
}

# Runs the command after $1, $2 and $3, and passes when it exits with status $2 and its findings
# are exactly the line $3, or when it prints no finding, when $3 is one of its errors. $1 names
# the check.
check() {
  local name=$1 want=$2 line=$3 out=$WORK/$1.out status=0 findings
  shift 3
  "$@" >"$out" 2>"$out.err" || status=$?
  findings=$(sed -n 's/^  finding: //p' "$out")
  if [ "$status" -eq "$want" ] &&
    { [ "$findings" = "$line" ] || { [ -z "$findings" ] && grep -qxF -- "$line" "$out.err"; }; }
  then
    echo "$name: exit status $status with \"$line\", as it must"
    return 0
  fi
  cat "$out" "$out.err" >&2
  echo "$name: exit status $status where $want with \"$line\" was due" >&2
  return 1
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
  cp "$WORK/granted/written.json" "$WORK/contact.json" || return 1
  check watcher 1 "the app contacted 127.0.0.1:$port" "$EXEC" --evaluate "$WORK/contact.json" \
    --hosts "$WORK/contact.txt" --run "$(cat "$WORK/granted/run")" --step granted
}

# Shows that the evaluation refuses evidence from another run, evidence it has judged before, a
# path outside .local/verify/ and one that leads out through a symlink, and that the verify mode
# refuses that symlink and a path where a file already is, and leaves that file.
check_refusals() {
  local granted=$WORK/granted outside status=0
  local outside_error="evidence and hosts must lie beneath .local/verify/ in a checkout"
  cp "$granted/written.json" "$WORK/replayed.json" || return 1
  check replayed 1 "the evidence is from another run" "$EXEC" --evaluate "$WORK/replayed.json" \
    --hosts "$granted/hosts.txt" --run "$(uuidgen)" --step granted || status=1
  check judged 1 "the evidence was judged before" "$EXEC" --evaluate "$granted/evidence.json" \
    --hosts "$granted/hosts.txt" --run "$(cat "$granted/run")" --step granted || status=1
  outside=$(mktemp -d) || return 1
  ln -s "$outside" "$WORK/link" || { rm -rf "$outside"; return 1; }
  check outside 2 "$outside_error" "$EXEC" --evaluate "$outside/evidence.json" \
    --hosts "$granted/hosts.txt" --run "$(cat "$granted/run")" --step granted || status=1
  check link 2 "$outside_error" "$EXEC" --evaluate "$WORK/link/evidence.json" \
    --hosts "$granted/hosts.txt" --run "$(cat "$granted/run")" --step granted || status=1
  check write 2 "evidence must lie beneath .local/verify/" "$EXEC" --verify \
    "$WORK/link/evidence.json" --run "$(uuidgen)" --fixture granted || status=1
  if [ -e "$outside/evidence.json" ]; then
    echo "write: the app wrote evidence outside .local/verify/" >&2
    status=1
  fi
  echo "1 1 start watch" >"$outside/probe.log" || { rm -rf "$outside"; return 1; }
  check mark 2 "the probe log must lie beneath .local/probe/" "$EXEC" --mark \
    "$WORK/link/probe.log" --name lock || status=1
  check summarize 2 "the probe log must lie beneath .local/probe/" "$EXEC" --summarize \
    "$WORK/link/probe.log" || status=1
  if [ "$(cat "$outside/probe.log")" != "1 1 start watch" ]; then
    echo "mark: the app wrote to a probe log outside .local/probe/" >&2
    status=1
  fi
  # A probe folder in a stand-in checkout holds a hard link to a log outside it.
  local linked=$WORK/repo/.local/probe/linked.log
  { mkdir -p "${linked%/*}" && : >"$WORK/repo/.git" && echo "1 1 start watch" >"$WORK/kept.log" &&
    ln "$WORK/kept.log" "$linked"; } || { rm -rf "$outside"; return 1; }
  check hardlink 2 "cannot open the probe log at $linked" "$EXEC" --mark "$linked" --name lock ||
    status=1
  if [ "$(cat "$WORK/kept.log")" != "1 1 start watch" ]; then
    echo "hardlink: the app wrote to a log through a hard link" >&2
    status=1
  fi
  rm -rf "$outside"
  cp "$granted/written.json" "$WORK/reused.json" || return 1
  check reused 2 "a file is already at the evidence path" "$EXEC" --verify "$WORK/reused.json" \
    --run "$(cat "$granted/run")" --fixture silent || status=1
  cmp -s "$granted/written.json" "$WORK/reused.json" ||
    { echo "reused: the app changed the earlier evidence" >&2; status=1; }
  return "$status"
}

# Shows that a look at the sockets that does not work stops the run while the process is alive.
# One stand-in for lsof lists no file, as lsof does for a process it may not inspect. The other
# lists the working folder and then fails, as a look cut short would.
check_unobserved() {
  local helper status=0 listed
  sleep 5 9>&- &
  helper=$!
  LSOF=$WORK/lsof
  for listed in '' 'echo p1; echo fcwd; echo tDIR; echo n/'; do
    printf '#!/bin/sh\n%s\necho "lsof: cannot inspect the process" >&2\nexit 1\n' "$listed" \
      >"$WORK/lsof" && chmod +x "$WORK/lsof" || { status=1; break; }
    check unobserved 2 \
      "lsof exited with status 1 and may not have listed every file of pid $helper, so its network contact is unknown" \
      watch_sockets "$helper" "$WORK/unobserved.txt" "$WORK/none" || status=1
  done
  LSOF=lsof
  kill "$helper" 2>/dev/null || true
  wait "$helper" 2>/dev/null || true
  return "$status"
}

case $MODE in
  single)
    run_step granted "" || keep $?
    ;;
  fixture)
    for step in granted screenLock denial partial revocation; do
      run_step "$step" "$step" || keep $?
    done
    check broken 1 "screenRecording test result is failed (timedOut)" run_step granted broken ||
      keep 1
    check silent 2 "granted: the app wrote no evidence" run_step granted silent || keep 1
    check_refusals || keep 1
    check_watcher || keep 1
    check_unobserved || keep 1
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
