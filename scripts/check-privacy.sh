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
trap 'rm -rf "$WORK"' EXIT

# Networking names. ModelClient is the only target allowed to use them.
SELECTORS='getStreamsToHost'
NET='URLSession|URLRequest|NSURLConnection|NSURLDownload|NWConnection|NWListener|NWBrowser'
NET="$NET|NWEndpoint|NWPathMonitor|nw_connection|nw_listener|nw_browser|CFNetwork|CFSocket|CFHost"
NET="$NET|CFStreamCreatePairWith|NetService|DNSService|SCNetworkReachability|WKWebView|NEVPN"
NET="$NET|NETunnel|MCSession|MCPeerID|$SELECTORS"
CALLS='socket|getaddrinfo|getnameinfo|gethostbyname2?|gethostbyaddr|sendto|recvfrom|res_query|res_search'
FRAMEWORKS='Network|NetworkExtension|WebKit|MultipeerConnectivity'
# In source, connect, bind, listen and accept are left to the binary check, because they are
# ordinary names for a project's own functions.
SOURCE_NET="$NET|import[[:space:]]+($FRAMEWORKS|CFNetwork|dnssd)|(^|[^[:alnum:]_.])($CALLS)\("
BINARY_NET="$NET|[[:space:]]_($CALLS|connect|connectx|bind|listen|accept|send|sendmsg|recv|recvmsg)$"
BINARY_NET="$BINARY_NET|[[:space:]]_res_[a-z0-9_]*(query|search|send)$|/($FRAMEWORKS)\.framework/"
# Images, video and audio, by extension. Content type is checked as well.
MEDIA_EXT='png|jpe?g|gif|heic|heif|tiff?|bmp|webp|svg|mov|mp4|m4v|avi|mkv|webm|wav|m4a|caf|aiff?|mp3'
# Text data files. One that holds a timestamp field and an input field is a recorded input stream.
DATA_EXT='json|jsonl|ndjson|csv|tsv|trace|plist|log'
TIME_KEY='timestamp|"(t|ts|time)"|(^|,)(t|ts|time)(,|$)'
INPUT_KEY='cursor|click|scroll|gaze|mouse|fixation|key_?categor'
ALLOWED='^(Fixtures/|App/Assets\.xcassets/)'

# $1: repository root. Reads the Core and App sources with comments removed.
check_source() {
  local list=$WORK/sources code=$WORK/code file status found=0
  [ -d "$1/Core" ] && [ -d "$1/App" ] || { echo "no Core or App folder in $1" >&2; return 2; }
  find "$1/Core" "$1/App" -type f \( -name '*.swift' -o -name '*.[chm]' -o -name '*.mm' \) \
    -print0 >"$list" || return 2
  while IFS= read -r -d '' file; do
    perl -0pe 's{/\*.*?\*/}{$& =~ tr/\n//cdr}gse; s{(^|[^:])//[^\n]*}{$1}gm' "$file" >"$code" ||
      return 2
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
    grep -E "$SELECTORS" "$syms.strings" >>"$hits" || status=$?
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

# $1: a text data file. Exits 0 when it looks like a recorded input stream and 1 when it does not.
looks_recorded() {
  local time=0 input=0
  grep -qiE "$TIME_KEY" "$1" || time=$?
  grep -qiE "$INPUT_KEY" "$1" || input=$?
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
    [ -f "$1/$path" ] || { echo "tracked file is missing: $path" >&2; return 2; }
    mime=$(file -b --mime-type "$1/$path") || { echo "file cannot read $path" >&2; return 2; }
    if [[ $path =~ $media || $mime =~ ^(image|video|audio)/ ]]; then
      echo "media outside Fixtures/ and the asset catalog: $path" >&2
      found=1
    elif [[ $path =~ $data ]]; then
      status=0
      looks_recorded "$1/$path" || status=$?
      [ "$status" -le 1 ] || return 2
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

# $1: source name, $2: -static for a library that stands in for libCore.a, empty for a dylib.
compile() {
  local out="$1.dylib"
  [ -z "$2" ] || out="lib$1.a"
  (cd "$SELF_TEST_DIR" && xcrun swiftc -parse-as-library -module-name Fake -emit-library $2 \
    -o "$out" "$1.swift" 2>/dev/null)
}

png() { printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006' >"$1"; }

self_test() {
  local repo products app
  SELF_TEST_DIR=$WORK/self-test SELF_TEST_FAILED=0
  repo=$SELF_TEST_DIR/repo products=$SELF_TEST_DIR/products
  app="$products/Fake App.app/Contents/MacOS"
  mkdir -p "$repo/Core" "$repo/App/Assets.xcassets" "$repo/Fixtures" "$repo/docs" "$app"
  echo 'public let value = 1' >"$repo/Core/Clean.swift"
  printf '// Only ModelClient owns URLSession.\n/* No NWConnection\n here. */ let value = 1\n' \
    >"$repo/App/Clean.swift"
  png "$repo/Fixtures/frame.png"
  png "$repo/App/Assets.xcassets/icon.png"
  printf 'month,amount\nJan,10\n' >"$repo/docs/budget.csv"
  git -C "$repo" init -q && git -C "$repo" add -A

  echo 'public func value() -> Int { 1 }' >"$SELF_TEST_DIR/clean.swift"
  printf 'import Foundation\npublic func s() -> URLSession { .shared }\n' >"$SELF_TEST_DIR/net.swift"
  printf 'import Darwin\npublic func d(_ a: UnsafePointer<sockaddr>) -> Int32 {\n' \
    >"$SELF_TEST_DIR/dns.swift"
  echo '  getnameinfo(a, 16, nil, 0, nil, 0, 0) }' >>"$SELF_TEST_DIR/dns.swift"
  printf 'import Foundation\npublic func b() -> AnyObject { NetServiceBrowser() }\n' \
    >"$SELF_TEST_DIR/bonjour.swift"
  compile clean -static && compile clean "" && compile net -static && compile net "" &&
    compile dns -static && compile bonjour "" || { echo "self-test cannot compile" >&2; return 2; }
  cp "$SELF_TEST_DIR/libclean.a" "$products/libCore.a"
  cp "$SELF_TEST_DIR/clean.dylib" "$app/Fake App"

  expect 0 "clean source passes, and comments may name networking APIs" check_source "$repo"
  expect 0 "clean binaries pass" check_binaries "$products"
  expect 0 "fixtures, the asset catalog and an ordinary CSV pass" check_media "$repo"

  echo 'let s = URLSession.shared' >"$repo/App/Planted.swift"
  expect 1 "URLSession in App source fails" check_source "$repo"
  echo 'let b = NetServiceBrowser()' >"$repo/App/Planted.swift"
  expect 1 "Bonjour in App source fails" check_source "$repo"
  rm "$repo/App/Planted.swift"
  echo 'func d() { getnameinfo(nil, 0, nil, 0, nil, 0, 0) }' >"$repo/Core/Planted.swift"
  expect 1 "a DNS call in Core source fails" check_source "$repo"
  rm "$repo/Core/Planted.swift"

  cp "$SELF_TEST_DIR/net.dylib" "$app/Fake App"
  expect 1 "URLSession in the app binary fails" check_binaries "$products"
  cp "$SELF_TEST_DIR/bonjour.dylib" "$app/Fake App"
  expect 1 "Bonjour in the app binary fails" check_binaries "$products"
  cp "$SELF_TEST_DIR/clean.dylib" "$app/Fake App"
  cp "$SELF_TEST_DIR/libnet.a" "$products/libCore.a"
  expect 1 "URLSession in libCore.a fails" check_binaries "$products"
  cp "$SELF_TEST_DIR/libdns.a" "$products/libCore.a"
  expect 1 "a DNS call in libCore.a fails" check_binaries "$products"
  expect 2 "a failing otool is an error, not a pass" without otool check_binaries "$products"
  expect 2 "a failing nm is an error, not a pass" without nm check_binaries "$products"
  expect 2 "a products folder without binaries fails" check_binaries "$repo"

  png "$repo/App/capture.dat"
  git -C "$repo" add App/capture.dat
  expect 1 "an image under a neutral name fails" check_media "$repo"
  expect 2 "a failing file tool is an error, not a pass" without file check_media "$repo"
  git -C "$repo" rm -q --cached App/capture.dat
  echo '[{"t": 1.5, "cursor": {"x": 10, "y": 20}}, {"t": 1.6, "click": "left"}]' \
    >"$repo/docs/session.json"
  git -C "$repo" add docs/session.json
  expect 1 "a recorded input stream in JSON fails" check_media "$repo"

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
