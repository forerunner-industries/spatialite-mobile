#!/usr/bin/env bash
# Builds $2/libmod_spatialite-linux-$3.so (SpatiaLite + GEOS, no PROJ) for the Linux arch $3 from the sources fetch-sources.sh put in $1.
# Run on the host, it runs itself in Docker, in the registry's Wolfi image for the arch, then loads the result into Wolfi's GDAL.
set -euo pipefail

BUILD="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=build/common.sh
source "$BUILD/common.sh"
PLATFORM=linux
TARGET="${3:?pass an arch: $(platform_targets linux | paste -sd ' ' -)}"

if [[ -z "${BASE_GLIBC:-}" ]]; then
  mkdir -p "$2"
  # The image's own glibc is the floor the library must load on, so record it before apk can upgrade it.
  # shellcheck disable=SC2016
  exec docker run --rm --platform "$(target_input .dockerPlatform)" \
    -v "$BUILD:/build:ro" -v "$(cd "$1" && pwd):/sources:ro" -v "$(cd "$2" && pwd):/out" \
    -e OWNER="$(id -u):$(id -g)" "$(target_input .image)" \
    sh -c 'BASE_GLIBC=$(/lib/libc.so.6 | sed -n "1s/.* version \([0-9.]*[0-9]\)\.*$/\1/p") && export BASE_GLIBC &&
      apk add --no-cache --quiet bash jq && exec bash /build/build-linux.sh /sources /out "$1"' sh "$TARGET"
fi

OUT=/out
WORK="$(mktemp -d)"
PREFIX="$WORK/prefix"
FILE=$(target_input .file)
SO="$OUT/$FILE"
UNSTRIPPED="$WORK/mod_spatialite.so"
NM="nm"
READELF="readelf"
GLIBC=$(target_input .glibc)
if [[ "$(uname -m)" != "$TARGET" ]]; then
  echo "the container runs $(uname -m), not $TARGET" >&2
  exit 1
fi
if [[ "$BASE_GLIBC" != "$GLIBC" ]]; then
  echo "the image has glibc $BASE_GLIBC, but build-inputs.json says $GLIBC" >&2
  exit 1
fi
run_phase "install the toolchain" apk apk add --no-cache build-base cmake bzip2 unzip
log "building $FILE with $(gcc --version | head -1) in glibc $BASE_GLIBC, $JOBS jobs"

mkdir -p "$PREFIX/lib" "$PREFIX/include"
unpack_sources /sources
build_geos "$PREFIX"
# SpatiaLite requires zlib, and Wolfi ships only a shared one.
(
  cd "$WORK"/src/zlib-*
  run_phase "configure zlib" zlib-config env CFLAGS="-O2 -fPIC" ./configure --static --prefix="$PREFIX"
  run_phase "build zlib" zlib-build make -j "$JOBS" install
)
link_geos_statically "$PREFIX" ar "$(g++ -print-file-name=libstdc++.a)" "$(g++ -print-file-name=libgcc_eh.a)" -lm
add_sqlite "$PREFIX" gcc ar

write_exports_map
# libtool links with g++ and asks for the shared libstdc++ and libgcc_s; --as-needed drops them, as nothing is left for them to provide.
configure_spatialite "$PREFIX" \
  SQLITE3_CFLAGS="-I$PREFIX/include" SQLITE3_LIBS="-L$PREFIX/lib -lsqlite3" \
  CFLAGS="-O2 -fPIC -I$PREFIX/include" CPPFLAGS="-I$PREFIX/include" \
  LDFLAGS="-L$PREFIX/lib -static-libgcc -Wl,--as-needed -Wl,--version-script=$WORK/exports.map -Wl,-z,noexecstack -Wl,-z,relro,-z,now"
run_phase "build SpatiaLite" spatialite-build make -j "$JOBS"

cp src/.libs/mod_spatialite.so "$UNSTRIPPED"
strip --strip-unneeded -o "$SO" "$UNSTRIPPED"
check_glibc_only() {
  if grep -qvE '^(libc|libm|ld-linux-[a-z0-9-]+)\.so\.[0-9]+$' <<< "$(needed_libraries)"; then
    fail "needs libraries beyond glibc: $(needed_libraries | tr '\n' ' ')"
  fi
}
# Every version the loader will ask for, weak references' included.
check_glibc_floor() {
  local floor
  floor=$(readelf -VW "$SO" | grep -o 'Name: GLIBC_[0-9.]*' | cut -d_ -f2 | sort -V | tail -1)
  if [[ "$(printf '%s\n' "$floor" "$GLIBC" | sort -V | tail -1)" != "$GLIBC" ]]; then
    fail "needs glibc $floor, newer than $GLIBC"
  fi
}
CHECKS+=("${ELF_CHECKS[@]}" check_glibc_only check_glibc_floor)
run_checks

# Load it into Wolfi's GDAL, whose own GEOS shares the process, as the server image does.
# gdal depends on any libgeos_c.so.1, and apk can pick a GEOS older than the one it was built against.
GDAL_GEOS=$(apk --no-cache search -q 'geos-3*' | grep -E '^geos-3\.[0-9]+$' | sort -V | tail -1 || true)
if [[ -z "$GDAL_GEOS" ]]; then
  echo "found no geos-3.N package to install beside GDAL" >&2
  exit 1
fi
run_phase "install GDAL" gdal-install apk add --no-cache gdal-tools "$GDAL_GEOS"
mkdir "$WORK/gdal"
cp "$SO" "$WORK/gdal/mod_spatialite.so"
SPATIALITE_VERSION=$(jq -r .spatialiteVersion "$INPUTS")
GEOS_VERSION=$("$PREFIX/bin/geos-config" --version)
export OGR_SQLITE_LOAD_EXTENSIONS="$WORK/gdal/mod_spatialite.so" SPATIALITE_VERSION GEOS_VERSION
# Runs a smoke test's steps as one gdal vector pipeline from $2 to $3.
gdal_pipeline() {
  local args=(! read "$2") token
  while IFS= read -r -d '' token; do args+=("$token"); done < <(jq -j '.steps[] | ("!", .[]) | . + "\u0000"' <<< "$1")
  gdal vector pipeline "${args[@]}" ! write -f GeoJSONSeq "$3"
}
run_smoke_tests gdal_pipeline
log "smoke tests passed in $(gdal --version | cut -d, -f1) with $GDAL_GEOS"

record_toolchain "$FILE" "$(gcc --version | head -1) in $(target_input .image)"
chown "$OWNER" "$SO" "$SO.toolchain"
rm -rf "$WORK"
log "built $SO"
