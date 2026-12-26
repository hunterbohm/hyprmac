#!/bin/bash
# Builds and runs the unit tests in app/tests against the app's sources (everything but main.swift), then the
# Luau tests for HyprMac's OmniWM module.
# usage: app/test.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
sources=()
for file in "$here"/Sources/*.swift; do
    [[ "$(basename "$file")" == main.swift ]] || sources+=("$file")
done
swiftc -j "$(/usr/sbin/sysctl -n hw.ncpu)" -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -framework AppKit -framework ApplicationServices \
  -o "$work/tests" "${sources[@]}" "$here/tests/main.swift"
"$work/tests"
# Reading mode's OmniWM module (config/omniwm/reading-mode.luau), against a fake `omniwm`.
command -v luau >/dev/null || { echo "app/test.sh: the reading mode tests need luau (brew install luau)" >&2; exit 1; }
(cd "$here/tests" && luau reading-mode.luau)
