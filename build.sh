#!/usr/bin/env bash
# Usage: ./build.sh ios|android [out-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PLATFORM="${1:-}"
OUT="${2:-$ROOT/out}"

if [[ "$PLATFORM" != ios && "$PLATFORM" != android ]]; then
  echo "usage: ./build.sh ios|android [out-dir]" >&2
  exit 1
fi

"$ROOT/build/fetch-sources.sh" "$ROOT/sources"
"$ROOT/build/build-$PLATFORM.sh" "$ROOT/sources" "$OUT"
