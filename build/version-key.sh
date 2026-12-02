#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
hash=$(git ls-files -z . | LC_ALL=C sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-12)
echo "$(jq -r .spatialiteVersion build-inputs.json)-$hash"
