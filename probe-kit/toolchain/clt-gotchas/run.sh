#!/bin/bash
# Reproduces the Command-Line-Tools-only gotchas. Writes nothing outside this directory
# (SwiftPM shared dirs are redirected into ./xct/.build/spm).
#  1. SwiftUI macros: @State (macOS 27 SDK only), @Entry and #Preview need compiler plugins that ship only with Xcode.
#  2. XCTest is unavailable; Swift Testing works (see SlapperSkeleton `make test`).
#  3. SDK version stamped into LC_BUILD_VERSION: plain swiftc vs SwiftPM (swiftbuild engine).
set -u
cd "$(dirname "$0")"
mkdir -p xct/.build/tmp && export TMPDIR="$PWD/xct/.build/tmp/"   # keep SwiftPM/driver temp files local
SDKS=/Library/Developer/CommandLineTools/SDKs
echo "swift: $(swift --version 2>&1 | head -1)"
echo "host plugins: $(ls /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins | tr '\n' ' ')"

echo; echo "== 1. typecheck SwiftUI property-wrapper / macro cases (target macOS 14.6)"
for f in a_attr b_qualified c_explicit d_other e_entry f_preview; do
  for sdk in MacOSX27.0 MacOSX26.5; do
    out=$(swiftc -swift-version 5 -typecheck -sdk "$SDKS/$sdk.sdk" -target arm64-apple-macos14.6 "$f.swift" 2>&1)
    rc=$?
    printf '%-12s %-11s rc=%d %s\n' "$f" "$sdk" "$rc" "$(echo "$out" | grep -m1 -o "error: .*" | cut -c1-110)"
  done
done

echo; echo "== 2. XCTest under swift test"
(cd xct && swift test --cache-path "$PWD/.build/spm/cache" --config-path "$PWD/.build/spm/config" \
    --security-path "$PWD/.build/spm/security" --manifest-cache local 2>&1 | grep -o "unable to resolve module dependency: .XCTest." | sort -u
 echo "swift test rc=${PIPESTATUS[0]}")

echo; echo "== 3. LC_BUILD_VERSION sdk stamped by plain swiftc"
mkdir -p .out
swiftc -target arm64-apple-macos14.6 hello.swift -o .out/hello 2>&1
vtool -show-build .out/hello | grep -E 'minos|sdk'
rm -rf .out
