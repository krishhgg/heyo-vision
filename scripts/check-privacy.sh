#!/bin/bash
# Checks the privacy rules in docs/privacy.md that a machine can check.
#
#   scripts/check-privacy.sh                  source and committed-media checks
#   scripts/check-privacy.sh --products DIR   also checks the binaries in a build products folder
#   scripts/check-privacy.sh --self-test      plants one violation of each kind and expects failure
#
# Each check exits 0 when clean, 1 on a violation and 2 when it cannot run.
set -euo pipefail
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Networking names. ModelClient is the only target allowed to use them.
NET='URLSession|URLRequest|NSURLConnection|NWConnection|NWListener|NWBrowser|NWEndpoint'
NET="$NET|NWPathMonitor|nw_connection|CFNetwork|CFSocket|CFStreamCreatePairWithSocket"
NET="$NET|SCNetworkReachability|WKWebView"
SOURCE_NET="$NET|import[[:space:]]+(Network|WebKit)|(^|[^[:alnum:]_.])(socket|getaddrinfo|gethostbyname)\("
BINARY_NET="$NET|[[:space:]]_(socket|connect|getaddrinfo|gethostbyname)$"
# Images, video, audio and recorded input streams.
MEDIA_EXT='png|jpe?g|gif|heic|heif|tiff?|bmp|webp|svg|mov|mp4|m4v|avi|mkv|webm'
MEDIA_EXT="$MEDIA_EXT|wav|m4a|caf|aiff?|mp3|jsonl|ndjson|csv|tsv|trace"
MEDIA_ALLOWED='^(Fixtures/|App/Assets\.xcassets/)'

# $1: repository root. Reads the Core and App sources.
check_source() {
  local status=0
  grep -rnE "$SOURCE_NET" "$1/Core" "$1/App" || status=$?
  case $status in
    0) echo "networking name in Core or App source" >&2; return 1 ;;
    1) return 0 ;;
    *) return 2 ;;
  esac
}

# $1: build products folder. Reads libCore.a and every file in the app's Contents/MacOS.
# The ModelClient framework lives in Contents/Frameworks and is not read.
check_binaries() {
  local list=$WORK/binaries syms=$WORK/symbols bin hits found=0 count=0
  [ -f "$1/libCore.a" ] || { echo "no libCore.a in $1" >&2; return 2; }
  printf '%s\0' "$1/libCore.a" >"$list"
  find "$1" -path '*.app/Contents/MacOS/*' -type f -print0 >>"$list" || return 2
  while IFS= read -r -d '' bin; do
    count=$((count + 1))
    nm -a "$bin" >"$syms" 2>/dev/null || { echo "nm cannot read $bin" >&2; return 2; }
    xcrun swift-demangle <"$syms" >"$syms.demangled" || return 2
    otool -L "$bin" >>"$syms" 2>/dev/null || true
    hits=$(cat "$syms" "$syms.demangled" | grep -E "$BINARY_NET" | sort -u) || true
    if [ -n "$hits" ]; then
      echo "networking symbol in $bin:" >&2
      echo "$hits" | sed 's/^/  /' >&2
      found=1
    fi
  done <"$list"
  [ "$count" -ge 2 ] || { echo "no app executable in $1" >&2; return 2; }
  return $found
}

# $1: repository root. Reads every file git tracks, by extension and by content type.
check_media() {
  local list=$WORK/files path found=0
  git -C "$1" ls-files -z >"$list" || return 2
  while IFS= read -r -d '' path; do
    [[ $path =~ $MEDIA_ALLOWED ]] && continue
    if echo "$path" | grep -qiE "\.($MEDIA_EXT)$" ||
      file -b --mime-type "$1/$path" | grep -qE '^(image|video|audio)/'; then
      echo "media or recorded input outside Fixtures/ and the asset catalog: $path" >&2
      found=1
    fi
  done <"$list"
  return $found
}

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

png() { printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006' >"$1"; }

self_test() {
  local repo products app name
  SELF_TEST_DIR=$WORK/self-test SELF_TEST_FAILED=0
  repo=$SELF_TEST_DIR/repo products=$SELF_TEST_DIR/products
  app="$products/Fake App.app/Contents/MacOS"
  mkdir -p "$repo/Core" "$repo/App/Assets.xcassets" "$repo/Fixtures" "$repo/docs" "$app"
  echo 'public let value = 1' >"$repo/Core/Clean.swift"
  echo 'let value = 1' >"$repo/App/Clean.swift"
  png "$repo/Fixtures/frame.png"
  png "$repo/App/Assets.xcassets/icon.png"
  git -C "$repo" init -q && git -C "$repo" add -A
  echo 'public func value() -> Int { 1 }' >"$SELF_TEST_DIR/clean.swift"
  printf 'import Foundation\npublic func s() -> URLSession { .shared }\n' >"$SELF_TEST_DIR/net.swift"
  for name in clean net; do
    (cd "$SELF_TEST_DIR" && xcrun swiftc -parse-as-library -module-name Core \
      -emit-library -static -o "lib$name.a" "$name.swift" &&
      xcrun swiftc -parse-as-library -module-name Fake -emit-library -o "$name.dylib" "$name.swift")
  done
  cp "$SELF_TEST_DIR/libclean.a" "$products/libCore.a"
  cp "$SELF_TEST_DIR/clean.dylib" "$app/Fake App"

  expect 0 "clean source passes" check_source "$repo"
  expect 0 "clean binaries pass" check_binaries "$products"
  expect 0 "media in Fixtures/ and the asset catalog passes" check_media "$repo"

  echo 'let s = URLSession.shared' >"$repo/App/Planted.swift"
  expect 1 "URLSession in App source fails" check_source "$repo"
  rm "$repo/App/Planted.swift"

  cp "$SELF_TEST_DIR/net.dylib" "$app/Fake App"
  expect 1 "URLSession in the app binary fails" check_binaries "$products"
  cp "$SELF_TEST_DIR/clean.dylib" "$app/Fake App"
  cp "$SELF_TEST_DIR/libnet.a" "$products/libCore.a"
  expect 1 "URLSession in libCore.a fails" check_binaries "$products"
  expect 2 "a products folder without binaries fails" check_binaries "$repo"

  png "$repo/App/capture.dat"
  git -C "$repo" add App/capture.dat
  expect 1 "an image under a neutral name fails" check_media "$repo"
  git -C "$repo" rm -q --cached App/capture.dat
  echo '{"x": 1}' >"$repo/docs/cursor.jsonl"
  git -C "$repo" add docs/cursor.jsonl
  expect 1 "a recorded input stream fails" check_media "$repo"

  [ "$SELF_TEST_FAILED" -eq 0 ] || { echo "self-test failed" >&2; return 1; }
  echo "self-test passed"
}

root=$(cd "$(dirname "$0")/.." && pwd)
case "${1:-}" in
  --self-test) self_test ;;
  --products | "")
    [ "${1:-}" != --products ] || [ -n "${2:-}" ] || { sed -n '4,6p' "$0" >&2 && exit 2; }
    status=0
    check_source "$root" || status=1
    check_media "$root" || status=1
    if [ -n "${2:-}" ]; then
      check_binaries "$2" || status=1
    else
      echo "binary check skipped: pass --products DIR" >&2
    fi
    [ "$status" -eq 0 ] && echo "privacy checks passed"
    exit "$status"
    ;;
  *) sed -n '4,6p' "$0" >&2 && exit 2 ;;
esac
