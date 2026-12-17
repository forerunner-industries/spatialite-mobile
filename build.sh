#!/usr/bin/env bash
# Usage: ./build.sh <platform> [out-dir] [target], with the platforms and their targets in build/build-inputs.json
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=build/common.sh
source "$ROOT/build/common.sh"
PLATFORM="${1:-}"
OUT="${2:-$ROOT/out}"

if ! platforms | grep -qx -- "$PLATFORM"; then
  echo "usage: ./build.sh $(platforms | paste -sd '|' -) [out-dir] [target]" >&2
  exit 1
fi

"$ROOT/build/fetch-sources.sh" "$ROOT/sources"
for target in ${3:-$(platform_targets "$PLATFORM")}; do
  "$ROOT/build/build-$PLATFORM.sh" "$ROOT/sources" "$OUT" "$target"
done
