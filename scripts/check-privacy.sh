#!/bin/bash
# Checks the privacy rules in docs/privacy.md that a machine can check.
#
#   scripts/check-privacy.sh                  source and tracked-file checks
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
# Tracked files are denied by default. A file passes when it sits in the folder for synthetic
# fixtures or in the asset catalog, or when its path is on this list and its content is text.
OPEN_DIRS='^(Fixtures/|App/Assets\.xcassets/)'
TEXT_PATHS='\.(swift|h|m|mm|c|md|sh|xcconfig)$|^(\.gitignore|\.swift-format|project\.yml|LICENSE)$'
TEXT_PATHS="$TEXT_PATHS|^\.github/workflows/[^/]+\.yml$|^Config/Local\.xcconfig\.example$"
TEXT_MIME='^(text/|application/json$|inode/x-empty$|application/x-empty$)'

# $1: repository root. Reads every file in Core and App as plain text, comments included.
check_source() {
  local links=$WORK/links hits=$WORK/source-hits status=0
  [ -d "$1/Core" ] && [ -d "$1/App" ] || { echo "no Core or App folder in $1" >&2; return 2; }
  find "$1/Core" "$1/App" -type l >"$links" || return 2
  if [ -s "$links" ]; then
    echo "symlink in Core or App:" >&2
    cat "$links" >&2
    return 1
  fi
  grep -rnE "$SOURCE_NET" "$1/Core" "$1/App" >"$hits" 2>"$hits.errors" || status=$?
  if [ "$status" -gt 1 ] || [ -s "$hits.errors" ]; then
    cat "$hits.errors" >&2
    return 2
  fi
  [ "$status" -eq 1 ] && return 0
  echo "networking name in Core or App:" >&2
  cat "$hits" >&2
  return 1
}

# $1: build products folder. Reads libCore.a and every Mach-O file anywhere in an app bundle,
# following symlinks and reading every architecture. The one exemption is the executable of the
# app's own ModelClient framework.
check_binaries() {
  local list=$WORK/binaries syms=$WORK/symbols hits=$WORK/hits bin kind status found=0 count=0
  local root=$1 core
  while [[ $root == */ && $root != / ]]; do root=${root%/}; done
  core=$root/libCore.a
  local exempt='^[^/]+\.app/Contents/Frameworks/ModelClient\.framework/(Versions/[^/]+/)?ModelClient$'
  [ -d "$root" ] || { echo "no products folder at $root" >&2; return 2; }
  printf '%s\0' "$core" >"$list"
  find -L "$root" -type f -path '*.app/*' -print0 >>"$list" || return 2
  while IFS= read -r -d '' bin; do
    [[ ${bin#"$root"/} =~ $exempt ]] && continue
    [ -f "$bin" ] && [ -r "$bin" ] || { echo "cannot read $bin" >&2; return 2; }
    kind=$(file -b "$bin") || { echo "file cannot read $bin" >&2; return 2; }
    if [ "$bin" = "$core" ]; then
      [[ $kind == *"ar archive"* ]] || { echo "libCore.a is not an archive" >&2; return 2; }
    elif [[ $kind != *Mach-O* && $kind != *"ar archive"* ]]; then
      continue
    fi
    count=$((count + 1))
    nm -arch all -a "$bin" >"$syms" 2>/dev/null || { echo "nm cannot read $bin" >&2; return 2; }
    [ "$bin" != "$core" ] || [ -s "$syms" ] || { echo "libCore.a has no symbols" >&2; return 2; }
    xcrun swift-demangle <"$syms" >"$syms.demangled" || return 2
    otool -arch all -L "$bin" >>"$syms" 2>/dev/null ||
      { echo "otool cannot read $bin" >&2; return 2; }
    strings -arch all -a "$bin" >"$syms.strings" || return 2
    status=0
    grep -hE "$BINARY_NET" "$syms" "$syms.demangled" >"$hits" || status=$?
    [ "$status" -le 1 ] || return 2
    status=0
    grep -E "$NET" "$syms.strings" >>"$hits" || status=$?
    [ "$status" -le 1 ] || return 2
    if [ -s "$hits" ]; then
      found=1
      echo "networking symbol in $bin:" >&2
      cat "$hits" >&2
    fi
  done <"$list"
  [ "$count" -ge 2 ] || { echo "no app executable in $root" >&2; return 2; }
  return $found
}

# $1: repository root. Reads every entry git tracks.
check_files() {
  local list=$WORK/files entry mode path mime found=0
  git -C "$1" ls-files -s -z >"$list" || return 2
  while IFS= read -r -d '' entry; do
    mode=${entry%% *} path=${entry#*$'\t'}
    if [ "$mode" != 100644 ] && [ "$mode" != 100755 ]; then
      echo "symlink or submodule: $path" >&2
      found=1
    elif [[ $path =~ $OPEN_DIRS ]]; then
      continue
    elif ! [[ $path =~ $TEXT_PATHS ]]; then
      echo "not on the allow list, so it belongs in Fixtures/ if it is synthetic data: $path" >&2
      found=1
    else
      [ -f "$1/$path" ] && [ ! -L "$1/$path" ] && [ -r "$1/$path" ] ||
        { echo "cannot read $path" >&2; return 2; }
      mime=$(file -b --mime-type "$1/$path") || { echo "file cannot read $path" >&2; return 2; }
      if ! [[ $mime =~ $TEXT_MIME ]]; then
        echo "content is $mime, not text: $path" >&2
        found=1
      fi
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

# $1: a tool to break, the rest: a check to run while that tool fails.
without() {
  local tool=$1 dir=$SELF_TEST_DIR/broken-$1
  shift
  mkdir -p "$dir"
  printf '#!/bin/sh\nexit 3\n' >"$dir/$tool"
  chmod +x "$dir/$tool"
  (PATH="$dir:$PATH" && "$@")
}

# $1: name, $2: compiler flags, where -static makes a library that stands in for libCore.a
# and anything else makes a dylib, $3: the Swift source.
compile() {
  local out="$1.dylib"
  [ "$2" != -static ] || out="lib$1.a"
  echo "$3" >"$SELF_TEST_DIR/$1.swift"
  (cd "$SELF_TEST_DIR" && xcrun swiftc -parse-as-library -module-name Fake -emit-library $2 \
    -o "$out" "$1.swift" 2>/dev/null)
}

# $1: description, $2: text to plant in an App source file. Expects the source check to reject it.
rejects_source() {
  echo "$2" >"$REPO/App/Planted.swift"
  expect 1 "$1" check_source "$REPO"
  rm "$REPO/App/Planted.swift"
}

# $1: description, $2: a compiled file, $3: where to put it. Expects the binary check to reject it.
rejects_binary() {
  rm -rf "$SELF_TEST_DIR/keep" && cp -R "$PRODUCTS" "$SELF_TEST_DIR/keep"
  mkdir -p "$(dirname "$3")" && cp "$SELF_TEST_DIR/$2" "$3"
  expect 1 "$1" check_binaries "$PRODUCTS"
  rm -rf "$PRODUCTS" && mv "$SELF_TEST_DIR/keep" "$PRODUCTS"
}

# $1: description, $2: path in the test repository, $3: content. Expects the tracked-file check
# to reject it.
rejects_file() {
  mkdir -p "$(dirname "$REPO/$2")" && printf '%b' "$3" >"$REPO/$2"
  git -C "$REPO" add "$2"
  expect 1 "$1" check_files "$REPO"
  git -C "$REPO" rm -q -f --cached "$2" && rm "$REPO/$2"
}

png() { printf '\211PNG\r\n\032\n\000\000\000\rIHDR\000\000\000\001\000\000\000\001\010\006' >"$1"; }

self_test() {
  SELF_TEST_DIR=$WORK/self-test SELF_TEST_FAILED=0
  REPO=$SELF_TEST_DIR/repo PRODUCTS=$SELF_TEST_DIR/products
  local app="$PRODUCTS/Fake App.app/Contents" foundation='import Foundation'
  mkdir -p "$REPO/Core" "$REPO/App/Assets.xcassets" "$REPO/Fixtures" "$REPO/docs" \
    "$REPO/.github/workflows" "$app/MacOS" "$app/Frameworks/ModelClient.framework"
  echo 'public let value = 1' >"$REPO/Core/Clean.swift"
  echo 'let slashes = "//"; func accept(host: Int) -> Int { host }' >"$REPO/App/Clean.swift"
  png "$REPO/Fixtures/frame.png"
  echo '[{"t": 1.5, "cursor": {"x": 1}}]' >"$REPO/Fixtures/session.json"
  png "$REPO/App/Assets.xcassets/icon.png"
  echo '# Notes' >"$REPO/docs/notes.md"
  echo '{"version": 1}' >"$REPO/.swift-format"
  echo 'MIT License' >"$REPO/LICENSE"
  echo 'name: Fake' | tee "$REPO/project.yml" >"$REPO/.github/workflows/ci.yml"
  : >"$REPO/App/Empty.swift"
  git -C "$REPO" init -q && git -C "$REPO" add -A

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
      NSClassFromString(\"NSURLSession\") != nil }" &&
    compile intel "-target x86_64-apple-macos14.0" \
      'import Darwin; public func k() -> Int32 { socket(2, 1, 0) }' &&
    lipo -create "$SELF_TEST_DIR/clean.dylib" "$SELF_TEST_DIR/intel.dylib" \
      -output "$SELF_TEST_DIR/fat.dylib" ||
    { echo "self-test cannot compile" >&2; return 2; }
  cp "$SELF_TEST_DIR/libclean.a" "$PRODUCTS/libCore.a"
  cp "$SELF_TEST_DIR/clean.dylib" "$app/MacOS/Fake App"
  cp "$SELF_TEST_DIR/net.dylib" "$app/Frameworks/ModelClient.framework/ModelClient"
  echo 'not code' >"$app/Info.plist"

  expect 0 "clean source passes" check_source "$REPO"
  expect 0 "clean binaries pass, and ModelClient may use the network" check_binaries "$PRODUCTS"
  expect 0 "a products path with a trailing slash passes too" check_binaries "$PRODUCTS//"
  expect 0 "source, docs, config, fixtures and the asset catalog pass" check_files "$REPO"

  rejects_source "URLSession in source fails" 'let s = URLSession.shared'
  rejects_source "Bonjour in source fails" 'let b = NetServiceBrowser()'
  rejects_source "a DNS call in source fails" 'func d() { getnameinfo(nil, 0, nil, 0, nil, 0, 0) }'
  rejects_source "a host lookup in source fails" 'let a = Host(name: "a.example").addresses'
  rejects_source "AsyncImage in source fails" 'let i = AsyncImage(url: nil)'
  rejects_source "a networking name in a comment fails" '// Only ModelClient owns URLSession.'
  rejects_source "code after a comment marker in a string fails" \
    'let ok = path.hasPrefix("//") && NSClassFromString("NSURLSession") != nil'
  rejects_source "code after a raw string fails" 'let r = #"foo "/*"#; let s = URLSession.shared'
  rejects_source "code after an interpolated string fails" \
    'let i = "\("//")"; let s = URLSession.shared'
  echo 'let s = URLSession.shared' >"$SELF_TEST_DIR/Linked.swift"
  ln -s "$SELF_TEST_DIR/Linked.swift" "$REPO/Core/Linked.swift"
  expect 1 "a symlinked source file fails" check_source "$REPO"
  rm "$REPO/Core/Linked.swift"
  echo 'let value = 2' >"$REPO/Core/Locked.swift" && chmod 000 "$REPO/Core/Locked.swift"
  expect 2 "an unreadable source file is an error, not a pass" check_source "$REPO"
  rm -f "$REPO/Core/Locked.swift"
  expect 2 "a failing grep is an error, not a pass" without grep check_source "$REPO"

  rejects_binary "URLSession in the app binary fails" net.dylib "$app/MacOS/Fake App"
  rejects_binary "Bonjour in the app binary fails" bonjour.dylib "$app/MacOS/Fake App"
  rejects_binary "a host lookup in the app binary fails" host.dylib "$app/MacOS/Fake App"
  rejects_binary "AsyncImage in the app binary fails" image.dylib "$app/MacOS/Fake App"
  rejects_binary "a networking class named in a string fails" reflect.dylib "$app/MacOS/Fake App"
  rejects_binary "URLSession in libCore.a fails" libnet.a "$PRODUCTS/libCore.a"
  rejects_binary "a DNS call in libCore.a fails" libdns.a "$PRODUCTS/libCore.a"
  rejects_binary "URLSession in another embedded framework fails" net.dylib \
    "$app/Frameworks/Other.framework/Other"
  rejects_binary "URLSession at the root of the app bundle fails" net.dylib "$app/../helper"
  rejects_binary "URLSession in a framework nested in ModelClient fails" net.dylib \
    "$app/Frameworks/ModelClient.framework/Frameworks/Other.framework/Other"
  rejects_binary "a networking call in one slice of a universal binary fails" fat.dylib \
    "$app/MacOS/Fake App"
  ln -s "$SELF_TEST_DIR/net.dylib" "$app/MacOS/helper"
  expect 1 "a symlink to a networking binary fails" check_binaries "$PRODUCTS"
  rm "$app/MacOS/helper"
  mkdir -p "$app/Resources" && cp "$SELF_TEST_DIR/net.dylib" "$app/Resources/blob"
  chmod 000 "$app/Resources/blob"
  expect 2 "an unreadable file in the bundle is an error, not a pass" check_binaries "$PRODUCTS"
  rm -f "$app/Resources/blob"
  : >"$PRODUCTS/libCore.a"
  expect 2 "an empty libCore.a is an error, not a pass" check_binaries "$PRODUCTS"
  cp "$SELF_TEST_DIR/clean.dylib" "$PRODUCTS/libCore.a"
  expect 2 "a libCore.a that is not an archive is an error" check_binaries "$PRODUCTS"
  cp "$SELF_TEST_DIR/libclean.a" "$PRODUCTS/libCore.a"
  expect 2 "a failing otool is an error, not a pass" without otool check_binaries "$PRODUCTS"
  expect 2 "a failing nm is an error, not a pass" without nm check_binaries "$PRODUCTS"
  expect 2 "a failing file tool is an error, not a pass" without file check_binaries "$PRODUCTS"
  expect 2 "a products folder without binaries fails" check_binaries "$REPO"

  rejects_file "a data file outside Fixtures/ fails" docs/session.json '{"\\u0074ime": 1, "click": 2}'
  rejects_file "a spreadsheet outside Fixtures/ fails" docs/budget.csv 'month,amount\nJan,10\n'
  rejects_file "a file with no known type fails" docs/capture.dat 'data'
  rejects_file "a property list outside the allow list fails" App/Settings.plist '<plist></plist>'
  png "$REPO/docs/diagram.md" && git -C "$REPO" add docs/diagram.md
  expect 1 "an image under an allowed name fails" check_files "$REPO"
  expect 2 "a failing file tool is an error, not a pass" without file check_files "$REPO"
  chmod 000 "$REPO/docs/diagram.md"
  expect 2 "an unreadable tracked file is an error, not a pass" check_files "$REPO"
  git -C "$REPO" rm -q -f --cached docs/diagram.md && rm -f "$REPO/docs/diagram.md"
  ln -s ../Fixtures/session.json "$REPO/docs/link.md" && git -C "$REPO" add docs/link.md
  expect 1 "a tracked symlink fails" check_files "$REPO"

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
    run check_files "$root"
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
