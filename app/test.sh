#!/bin/bash
# Builds and runs the unit tests in app/tests against the app's sources (everything but main.swift).
# usage: app/test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
sources=()
for file in "$here"/Sources/*.swift; do
    [[ "$(basename "$file")" == main.swift ]] || sources+=("$file")
done
swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -framework AppKit -framework ApplicationServices \
  -o "$work/tests" "${sources[@]}" "$here/tests/main.swift"
"$work/tests"
