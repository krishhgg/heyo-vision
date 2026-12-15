#!/bin/bash
# Checks the privacy rules in docs/privacy.md that a machine can check.
#
#   scripts/check-privacy.sh                  source and committed-file checks
#   scripts/check-privacy.sh --products DIR   also checks the binaries in a build products folder
#   scripts/check-privacy.sh --self-test      plants violations of each kind and expects failure
#
# Each check exits 0 when clean, 1 on a violation and 2 when it cannot run.
set -euo pipefail
WORK=$(mktemp -d)
trap 'chmod -R u+rw "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

# Networking names. ModelClient is the only target allowed to use them.
NET='URLSession|URLRequest|NSURLConnection|NSURLDownload|NWConnection|NWListener|NWBrowser'
NET="$NET|NWEndpoint|NWPathMonitor|nw_connection|nw_listener|nw_browser|CFNetwork|CFSocket|CFHost"
NET="$NET|CFStreamCreatePairWith|getStreamsToHost|NetService|DNSService|SCNetworkReachability"
NET="$NET|NSHost|hostWithName|hostWithAddress|AsyncImage|WKWebView|NEVPN|NETunnel|MCSession|MCPeerID"
CALLS='socket|getaddrinfo|getnameinfo|gethostbyname2?|gethostbyaddr|sendto|recvfrom|res_query|res_search'
FRAMEWORKS='Network|NetworkExtension|WebKit|MultipeerConnectivity'
# In source, connect, bind, listen and accept are left to the binary check, because they are
# ordinary names for a project's own functions.
SOURCE_NET="$NET|import[[:space:]]+($FRAMEWORKS|CFNetwork|dnssd)|(^|[^[:alnum:]_])Host[(.]"
SOURCE_NET="$SOURCE_NET|(^|[^[:alnum:]_.])($CALLS)\("
BINARY_NET="$NET|[[:space:]]_($CALLS|connect|connectx|bind|listen|accept|send|sendmsg|recv|recvmsg)$"
BINARY_NET="$BINARY_NET|[[:space:]]_res_[a-z0-9_]*(query|search|send)$|/($FRAMEWORKS)\.framework/"
# Removes comments and keeps strings. It follows nested block comments, and it knows that a
# comment marker inside a string is not a comment.
STRIP='undef $/; $_ = <STDIN>; $_ = "" unless defined; my $depth = 0;
while ((pos($_) || 0) < length($_)) {
  if ($depth) {
    /\G(?:(\/\*)|(\*\/)|(\n)|.)/gcs or last;
    $depth++ if defined $1; $depth-- if defined $2; print "\n" if defined $3;
  } else {
    /\G(?:(\/\*)|("""(?:\\.|[^\\])*?"""|"(?:\\.|[^"\\\n])*")|\/\/[^\n]*|(.))/gcs or last;
    if (defined $1) { $depth = 1 } elsif (defined $2) { print $2 } elsif (defined $3) { print $3 }
  }
}'
# Images, video and audio, by extension. Content type is checked as well.
MEDIA_EXT='png|jpe?g|gif|heic|heif|tiff?|bmp|webp|svg|mov|mp4|m4v|avi|mkv|webm|wav|m4a|caf|aiff?|mp3'
# Text data formats that can hold a recording. A file whose field names include a time field
# and an input field is a recorded input stream. Values are not read.
DATA_EXT='json|jsonl|ndjson|csv|tsv|plist'
TIME_NAME='^(t|ts)$|timestamp|nanoseconds|monotonic'
TIME_NAME="$TIME_NAME|time(_?(ms|ns|us|s|sec|secs|seconds|nanos|millis))?$"
INPUT_NAME='cursor|click|scroll|gaze|mouse|pointer|fixation|key_?categor'
ALLOWED='^(Fixtures/|App/Assets\.xcassets/)'

# $1: repository root. Reads the Core and App sources with comments removed.
check_source() {
  local list=$WORK/sources code=$WORK/code file status found=0
  [ -d "$1/Core" ] && [ -d "$1/App" ] || { echo "no Core or App folder in $1" >&2; return 2; }
  find "$1/Core" "$1/App" -type f \( -name '*.swift' -o -name '*.[chm]' -o -name '*.mm' \) \
    -print0 >"$list" || return 2
  while IFS= read -r -d '' file; do
    [ -r "$file" ] || { echo "cannot read $file" >&2; return 2; }
    perl -e "$STRIP" <"$file" >"$code" || return 2
    status=0
    grep -nE "$SOURCE_NET" "$code" >"$code.hits" || status=$?
    [ "$status" -le 1 ] || return 2
    if [ "$status" -eq 0 ]; then
      echo "networking name in ${file#"$1"/}:" >&2
      sed 's/^/  /' "$code.hits" >&2
      found=1
    fi
  done <"$list"
  return $found
}

# $1: build products folder. Reads libCore.a and every file in the app's Contents/MacOS.
# The ModelClient framework lives in Contents/Frameworks and is not read.
check_binaries() {
  local list=$WORK/binaries syms=$WORK/symbols hits=$WORK/hits bin status found=0 count=0
  [ -f "$1/libCore.a" ] || { echo "no libCore.a in $1" >&2; return 2; }
  printf '%s\0' "$1/libCore.a" >"$list"
  find "$1" -path '*.app/Contents/MacOS/*' -type f -print0 >>"$list" || return 2
  while IFS= read -r -d '' bin; do
    count=$((count + 1))
    nm -a "$bin" >"$syms" 2>/dev/null || { echo "nm cannot read $bin" >&2; return 2; }
    xcrun swift-demangle <"$syms" >"$syms.demangled" || return 2
    otool -L "$bin" >>"$syms" 2>/dev/null || { echo "otool cannot read $bin" >&2; return 2; }
    strings -a "$bin" >"$syms.strings" || return 2
    status=0
    grep -hE "$BINARY_NET" "$syms" "$syms.demangled" >"$hits" || status=$?
    [ "$status" -le 1 ] || return 2
    status=0
    grep -E "$NET" "$syms.strings" >>"$hits" || status=$?
    [ "$status" -le 1 ] || return 2
    if [ -s "$hits" ]; then
      echo "networking symbol in $bin:" >&2
      sed 's/^/  /' "$hits" >&2
      found=1
    fi
  done <"$list"
  [ "$count" -ge 2 ] || { echo "no app executable in $1" >&2; return 2; }
  return $found
}

# $1: a text data file, $2: its extension. Writes the file's field names, one per line.
field_names() {
  local raw=$WORK/raw names=$WORK/names status=0
  case $2 in
    csv | tsv)
      head -n 1 "$1" >"$raw" || return 2
      tr ',\t' '\n\n' <"$raw" | tr -d '"\r ' >"$names" || return 2
      ;;
    plist)
      plutil -convert xml1 -o "$raw" "$1" 2>/dev/null || return 2
      grep -oE '<key>[^<]*</key>' "$raw" | sed -E 's/<\/?key>//g' >"$names" || status=$?
      ;;
    *) grep -oE '"[^"]+"[[:space:]]*:' "$1" | sed -E 's/^"//; s/"[[:space:]]*:$//' >"$names" ||
      status=$? ;;
  esac
  [ "$status" -le 1 ] || return 2
}

# $1: a text data file, $2: its extension. Exits 0 when the file looks like a recorded input
# stream and 1 when it does not.
looks_recorded() {
  local time=0 input=0
  field_names "$1" "$2" || return 2
  grep -qiE "$TIME_NAME" "$WORK/names" || time=$?
  grep -qiE "$INPUT_NAME" "$WORK/names" || input=$?
  [ "$time" -le 1 ] && [ "$input" -le 1 ] || return 2
  [ "$time" -eq 0 ] && [ "$input" -eq 0 ]
}

# $1: repository root. Reads every file git tracks outside Fixtures/ and the asset catalog.
# The body is a subshell so that nocasematch stays local.
check_media() (
  list=$WORK/files found=0 media="\\.($MEDIA_EXT)\$" data="\\.($DATA_EXT)\$"
  shopt -s nocasematch
  git -C "$1" ls-files -z >"$list" || return 2
  while IFS= read -r -d '' path; do
    [[ $path =~ $ALLOWED ]] && continue
    [ -f "$1/$path" ] && [ -r "$1/$path" ] || { echo "cannot read $path" >&2; return 2; }
    mime=$(file -b --mime-type "$1/$path") || { echo "file cannot read $path" >&2; return 2; }
    if [[ $path =~ $media || $mime =~ ^(image|video|audio)/ ]]; then
      echo "media outside Fixtures/ and the asset catalog: $path" >&2
      found=1
    elif [[ $path =~ $data ]]; then
      status=0
      looks_recorded "$1/$path" "${BASH_REMATCH[1]}" || status=$?
      [ "$status" -le 1 ] || { echo "cannot read the fields of $path" >&2; return 2; }
      if [ "$status" -eq 0 ]; then
        echo "recorded input outside Fixtures/: $path" >&2
        found=1
      fi
    fi
  done <"$list"
  return $found
)

# $1: wanted exit status, $2: description, the rest: the check to run.
expect() {
  local want=$1 what=$2 got=0
  shift 2
  "$@" >/dev/null 2>&1 || got=$?
  if [ "$got" -eq "$want" ]; then echo "ok: $what"; else
    echo "FAILED: $what (exit $got, wanted $want)"
    SELF_TEST_FAILED=1
  fi
}

# $1: a tool to break, the rest: a check to run while that tool fails.
without() {
  local tool=$1 dir=$SELF_TEST_DIR/broken-$1
  shift
  mkdir -p "$dir"
  printf '#!/bin/sh\nexit 3\n' >"$dir/$tool"
  chmod +x "$dir/$tool"
  (PATH="$dir:$PATH" && "$@")
}

# $1: name, $2: -static for a library that stands in for libCore.a or empty for a dylib,
# $3: the Swift source.
compile() {
  local out="$1.dylib"
  [ -z "$2" ] || out="lib$1.a"
  echo "$3" >"$SELF_TEST_DIR/$1.swift"
  (cd "$SELF_TEST_DIR" && xcrun swiftc -parse-as-library -module-name Fake -emit-library $2 \
    -o "$out" "$1.swift" 2>/dev/null)
}

# $1: description, $2: Swift source to plant in App. Expects the source check to reject it.
rejects_source() {
  echo "$2" >"$REPO/App/Planted.swift"
  expect 1 "$1" check_source "$REPO"
  rm "$REPO/App/Planted.swift"
}

# $1: description, $2: a compiled file, $3: where to put it. Expects the binary check to reject it.
rejects_binary() {
  cp "$PRODUCTS/libCore.a" "$SELF_TEST_DIR/keep.a" && cp "$APP/Fake App" "$SELF_TEST_DIR/keep.dylib"
  cp "$SELF_TEST_DIR/$2" "$3"
  expect 1 "$1" check_binaries "$PRODUCTS"
  cp "$SELF_TEST_DIR/keep.a" "$PRODUCTS/libCore.a" && cp "$SELF_TEST_DIR/keep.dylib" "$APP/Fake App"
}

# $1: description, $2: file name, $3: content. Expects the media check to reject the tracked file.
rejects_file() {
  printf '%b' "$3" >"$REPO/docs/$2"
  git -C "$REPO" add "docs/$2"
  expect 1 "$1" check_media "$REPO"
  git -C "$REPO" rm -q -f --cached "docs/$2" && rm "$REPO/docs/$2"
}

png() { printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006' >"$1"; }

self_test() {
  SELF_TEST_DIR=$WORK/self-test SELF_TEST_FAILED=0
  REPO=$SELF_TEST_DIR/repo PRODUCTS=$SELF_TEST_DIR/products
  APP="$PRODUCTS/Fake App.app/Contents/MacOS"
  mkdir -p "$REPO/Core" "$REPO/App/Assets.xcassets" "$REPO/Fixtures" "$REPO/docs" "$APP"
  echo 'public let value = 1' >"$REPO/Core/Clean.swift"
  printf '// Only ModelClient owns URLSession.\n/* No /* URLSession */ NWConnection\n here. */\n' \
    >"$REPO/App/Clean.swift"
  echo 'let slashes = "//"; func accept(host: Int) -> Int { host }' >>"$REPO/App/Clean.swift"
  png "$REPO/Fixtures/frame.png"
  png "$REPO/App/Assets.xcassets/icon.png"
  printf 'timestamp,amount,item\n1,10,Wireless mouse\n' >"$REPO/docs/budget.csv"
  echo '{"timeout": 5, "note": "scroll speed"}' >"$REPO/docs/settings.json"
  git -C "$REPO" init -q && git -C "$REPO" add -A

  local foundation='import Foundation'
  compile clean -static 'public func value() -> Int { 1 }' &&
    compile clean "" 'public func value() -> Int { 1 }' &&
    compile net -static "$foundation; public func s() -> URLSession { .shared }" &&
    compile net "" "$foundation; public func s() -> URLSession { .shared }" &&
    compile dns -static 'import Darwin; public func d(_ a: UnsafePointer<sockaddr>) -> Int32 {
      getnameinfo(a, 16, nil, 0, nil, 0, 0) }' &&
    compile bonjour "" "$foundation; public func b() -> AnyObject { NetServiceBrowser() }" &&
    compile host "" "$foundation; public func h() -> [String] { Host(name: \"a.example\").addresses }" &&
    compile image "" 'import SwiftUI; public func i() -> some View { AsyncImage(url: nil) }' &&
    compile reflect "" "$foundation; public func r() -> Bool {
      NSClassFromString(\"NSURLSession\") != nil }" ||
    { echo "self-test cannot compile" >&2; return 2; }
  cp "$SELF_TEST_DIR/libclean.a" "$PRODUCTS/libCore.a"
  cp "$SELF_TEST_DIR/clean.dylib" "$APP/Fake App"

  expect 0 "clean source passes, and comments may name networking APIs" check_source "$REPO"
  expect 0 "clean binaries pass" check_binaries "$PRODUCTS"
  expect 0 "fixtures, the asset catalog and ordinary data files pass" check_media "$REPO"

  rejects_source "URLSession in source fails" 'let s = URLSession.shared'
  rejects_source "Bonjour in source fails" 'let b = NetServiceBrowser()'
  rejects_source "a DNS call in source fails" 'func d() { getnameinfo(nil, 0, nil, 0, nil, 0, 0) }'
  rejects_source "a host lookup in source fails" 'let a = Host(name: "a.example").addresses'
  rejects_source "AsyncImage in source fails" 'let i = AsyncImage(url: nil)'
  rejects_source "code after a comment marker in a string fails" \
    'let ok = path.hasPrefix("//") && NSClassFromString("NSURLSession") != nil'
  echo 'let s = URLSession.shared' >"$REPO/Core/Locked.swift" && chmod 000 "$REPO/Core/Locked.swift"
  expect 2 "an unreadable source file is an error, not a pass" check_source "$REPO"
  rm -f "$REPO/Core/Locked.swift"
  expect 2 "a failing perl is an error, not a pass" without perl check_source "$REPO"

  rejects_binary "URLSession in the app binary fails" net.dylib "$APP/Fake App"
  rejects_binary "Bonjour in the app binary fails" bonjour.dylib "$APP/Fake App"
  rejects_binary "a host lookup in the app binary fails" host.dylib "$APP/Fake App"
  rejects_binary "AsyncImage in the app binary fails" image.dylib "$APP/Fake App"
  rejects_binary "a networking class named in a string fails" reflect.dylib "$APP/Fake App"
  rejects_binary "URLSession in libCore.a fails" libnet.a "$PRODUCTS/libCore.a"
  rejects_binary "a DNS call in libCore.a fails" libdns.a "$PRODUCTS/libCore.a"
  expect 2 "a failing otool is an error, not a pass" without otool check_binaries "$PRODUCTS"
  expect 2 "a failing nm is an error, not a pass" without nm check_binaries "$PRODUCTS"
  expect 2 "a products folder without binaries fails" check_binaries "$REPO"

  rejects_file "a recording in JSON fails" session.json '[{"t": 1.5, "cursor": {"x": 1}}]'
  rejects_file "a recording in JSON lines fails" session.jsonl '{"timestamp": 1, "click": "left"}\n'
  rejects_file "a recording in CSV fails" session.csv 'time_ms,gazeX,gazeY\n1,2,3\n'
  rejects_file "a recording in TSV fails" session.tsv 'time\tcursorX\tcursorY\n1\t2\t3\n'
  rejects_file "a recording in a plist fails" session.plist \
    '<plist version="1.0"><dict><key>time</key><real>1</real><key>cursorX</key><real>2</real></dict></plist>'
  png "$REPO/docs/capture.dat"
  git -C "$REPO" add docs/capture.dat
  expect 1 "an image under a neutral name fails" check_media "$REPO"
  expect 2 "a failing file tool is an error, not a pass" without file check_media "$REPO"
  chmod 000 "$REPO/docs/capture.dat"
  expect 2 "an unreadable tracked file is an error, not a pass" check_media "$REPO"

  [ "$SELF_TEST_FAILED" -eq 0 ] || { echo "self-test failed" >&2; return 1; }
  echo "self-test passed"
}

root=$(cd "$(dirname "$0")/.." && pwd)
run() {
  local got=0
  "$@" || got=$?
  [ "$got" -le "$status" ] || status=$got
}
case "${1:-}" in
  --self-test) self_test ;;
  --products | "")
    [ "${1:-}" != --products ] || [ -n "${2:-}" ] || { sed -n '4,6p' "$0" >&2 && exit 2; }
    status=0
    run check_source "$root"
    run check_media "$root"
    if [ -n "${2:-}" ]; then
      run check_binaries "$2"
    else
      echo "binary check skipped: pass --products DIR" >&2
    fi
    [ "$status" -ne 0 ] || echo "privacy checks passed"
    exit "$status"
    ;;
  *) sed -n '4,6p' "$0" >&2 && exit 2 ;;
esac
