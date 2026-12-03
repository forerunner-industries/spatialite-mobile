#!/usr/bin/env bash
# Usage: ./build.sh ios|android [out-dir] [android-abi]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
PLATFORM="${1:-}"
OUT="${2:-$ROOT/out}"

if [[ "$PLATFORM" != ios && "$PLATFORM" != android ]]; then
  echo "usage: ./build.sh ios|android [out-dir] [android-abi]" >&2
  exit 1
fi

"$ROOT/build/fetch-sources.sh" "$ROOT/sources"
if [[ "$PLATFORM" == ios ]]; then
  "$ROOT/build/build-ios.sh" "$ROOT/sources" "$OUT"
  exit
fi
for abi in ${3:-$(jq -r '.androidAbis[]' "$ROOT/build/build-inputs.json")}; do
  "$ROOT/build/build-android.sh" "$ROOT/sources" "$OUT" "$abi"
done
