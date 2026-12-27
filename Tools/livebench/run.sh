#!/bin/bash
# Builds and runs the live bench. CORPUS points at the song folder (see README.md); any other
# variables (SONGS, HOLD, OFFLINE, STRUCTURE, ...) pass through to the bench.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
for m in CDrumlessShim CDrumlessEngine DrumlessCore; do ln -sfn "../../../Sources/$m" "$HERE/Sources/$m"; done
cd "$HERE"
swift build -c release
exec .build/release/LiveBench "$@"
