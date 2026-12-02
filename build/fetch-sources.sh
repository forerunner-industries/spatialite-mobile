#!/usr/bin/env bash
# Downloads the upstream sources listed in build-inputs.json into $1 and checks their sha256s. Files already there with the right sha256 are kept.
set -euo pipefail

INPUTS="$(cd "$(dirname "$0")" && pwd)/build-inputs.json"
DEST="$1"

mkdir -p "$DEST"
for name in $(jq -r '.sources | keys[]' "$INPUTS"); do
  file=$(jq -r ".sources.$name.file" "$INPUTS")
  url=$(jq -r ".sources.$name.url" "$INPUTS")
  sha256=$(jq -r ".sources.$name.sha256" "$INPUTS")
  if ! echo "$sha256  $DEST/$file" | shasum -a 256 -c --status 2> /dev/null; then
    curl -fsSL "$url" -o "$DEST/$file"
  fi
  echo "$sha256  $DEST/$file" | shasum -a 256 -c --quiet
done
