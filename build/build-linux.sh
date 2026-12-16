#!/usr/bin/env bash
# Builds $2/libmod_spatialite-linux-$3.so (SpatiaLite + GEOS, no PROJ) for the Linux arch $3 from the sources fetch-sources.sh put in $1.
# The build runs in Docker, in the Wolfi image pinned in build-inputs.json; see build-linux-in-wolfi.sh.
set -euo pipefail

BUILD="$(cd "$(dirname "$0")" && pwd)"
SOURCES="$(cd "$1" && pwd)"
mkdir -p "$2" && OUT="$(cd "$2" && pwd)"
INPUTS="$BUILD/build-inputs.json"
ARCH="${3:?pass an arch: $(jq -r '.linuxArchs | join(", ")' "$INPUTS")}"
case "$ARCH" in
  x86_64) PLATFORM=linux/amd64 ;;
  aarch64) PLATFORM=linux/arm64 ;;
  *)
    echo "unknown arch $ARCH" >&2
    exit 1
    ;;
esac

# The image's own glibc is the floor the library must load on, so record it before apk can upgrade it.
# shellcheck disable=SC2016
docker run --rm --platform "$PLATFORM" \
  -v "$BUILD:/build:ro" -v "$SOURCES:/sources:ro" -v "$OUT:/out" \
  -e OWNER="$(id -u):$(id -g)" \
  "$(jq -r .linuxBuildImage "$INPUTS")" \
  sh -c 'BASE_GLIBC=$(/lib/libc.so.6 | sed -n "1s/.* version \([0-9.]*[0-9]\)\.*$/\1/p") && export BASE_GLIBC &&
    apk add --no-cache --quiet bash && exec bash /build/build-linux-in-wolfi.sh "$@"' sh "$ARCH"
