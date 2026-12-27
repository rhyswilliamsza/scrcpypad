#!/bin/bash
# Needs Go.
set -euo pipefail
cd "$(dirname "$0")"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
(cd fakeadbd && go build -o "$work/fakeadbd" .)
FAKEADBD="$work/fakeadbd" swift test --package-path ../Packages/ScrcpyKit "$@"
