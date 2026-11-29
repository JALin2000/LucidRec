#!/bin/bash
set -euo pipefail
project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/localverbatim-ux-tests.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
sources=()
for source in "$project"/Sources/LocalVerbatim/*.swift; do
    if [[ "${source##*/}" != LocalVerbatimApp.swift ]]; then sources+=("$source"); fi
done
swiftc -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library \
 -module-cache-path "${LOCALVERBATIM_TEST_MODULE_CACHE:-$scratch/modules}" \
 "${sources[@]}" "$project/tests/test_ux.swift" -o "$scratch/check"
LOCALVERBATIM_ROOT="$scratch/data" "$scratch/check"
