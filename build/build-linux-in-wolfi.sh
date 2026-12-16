#!/usr/bin/env bash
# Runs inside the pinned Wolfi image (see build-linux.sh): builds /out/libmod_spatialite-linux-$1.so from /sources, checks it, then loads it into Wolfi's GDAL.
set -euo pipefail
trap 'echo "build-linux-in-wolfi.sh: line $LINENO failed" >&2' ERR

ARCH="$1"
INPUTS=/build/build-inputs.json
WORK="$(mktemp -d)"
PREFIX="$WORK/prefix"
SO="/out/libmod_spatialite-linux-$ARCH.so"

log() { printf '[%3dm%02ds] %s\n' $((SECONDS / 60)) $((SECONDS % 60)) "$*"; }
free_mb() { awk '/MemAvailable/ {print int($2 / 1024)}' /proc/meminfo; }

# Runs "$@" with its output in $WORK/$2.log, and logs its start, its finish and a line a minute while it runs.
run_phase() {
  local name="$1" logfile="$WORK/$2.log" start=$SECONDS next=$((SECONDS + 60)) pid status=0 pct elapsed
  shift 2
  log "$name: started"
  "$@" > "$logfile" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2> /dev/null; do
    sleep 2
    if ((SECONDS >= next)); then
      next=$((SECONDS + 60))
      elapsed=$((SECONDS - start))
      pct=$(grep -o '^\[ *[0-9]*%\]' "$logfile" | tail -1 | tr -dc 0-9 || true)
      if [[ -n "$pct" && "$pct" -gt 0 ]]; then
        log "$name: $pct% done, ${elapsed}s elapsed, about $((elapsed * (100 - pct) / pct))s left, $(free_mb) MB free"
      else
        log "$name: ${elapsed}s elapsed, $(wc -l < "$logfile") log lines, $(free_mb) MB free"
      fi
    fi
  done
  wait "$pid" || status=$?
  if ((status != 0)); then
    tail -40 "$logfile" >&2
    log "$name: failed after $((SECONDS - start))s" >&2
    exit "$status"
  fi
  log "$name: finished in $((SECONDS - start))s"
}

# GEOS's C++ needs about 1 GB a compiler process.
JOBS=$(($(free_mb) / 1024))
JOBS=$((JOBS < 1 ? 1 : JOBS > $(nproc) ? $(nproc) : JOBS))
if [[ "$(uname -m)" != "$ARCH" ]]; then
  echo "the container runs $(uname -m), not $ARCH" >&2
  exit 1
fi
log "building for $ARCH in glibc $BASE_GLIBC with $JOBS jobs"
run_phase "install the toolchain" apk apk add --no-cache build-base cmake bzip2 unzip jq
log "$(gcc --version | head -1), $(cmake --version | head -1)"

mkdir -p "$PREFIX/lib" "$PREFIX/include"
cd "$WORK"
tar xjf "/sources/$(jq -r .sources.geos.file "$INPUTS")"
tar xzf "/sources/$(jq -r .sources.spatialite.file "$INPUTS")"
tar xzf "/sources/$(jq -r .sources.autoconf.file "$INPUTS")"
tar xzf "/sources/$(jq -r .sources.zlib.file "$INPUTS")"
unzip -q "/sources/$(jq -r .sources.sqlite.file "$INPUTS")"

run_phase "configure GEOS" geos-config cmake -S geos-* -B build-geos \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
  -DBUILD_BENCHMARKS=OFF -DBUILD_DOCUMENTATION=OFF -DBUILD_GEOSOP=OFF \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib
run_phase "build GEOS" geos-build cmake --build build-geos -j "$JOBS"
run_phase "install GEOS" geos-install cmake --install build-geos

# SpatiaLite requires zlib, and Wolfi ships only a shared one.
cd zlib-*
run_phase "configure zlib" zlib-config env CFLAGS="-O2 -fPIC" ./configure --static --prefix="$PREFIX"
run_phase "build zlib" zlib-build make -j "$JOBS" install
cd "$WORK"

# configure links -lgeos_c alone, so make libgeos_c.a a linker script that also pulls GEOS C++, a static libstdc++ and the static unwinder.
printf "CREATE %s\nADDLIB %s\nADDLIB %s\nSAVE\nEND\n" \
  "$PREFIX/lib/libgeos_all.a" "$PREFIX/lib/libgeos_c.a" "$PREFIX/lib/libgeos.a" | ar -M
echo "INPUT($PREFIX/lib/libgeos_all.a $(g++ -print-file-name=libstdc++.a) $(g++ -print-file-name=libgcc_eh.a) -lm)" > "$PREFIX/lib/libgeos_c.a"

# Headers only; mod_spatialite calls SQLite through the host's sqlite3_api table.
cp sqlite-amalgamation-*/sqlite3.h sqlite-amalgamation-*/sqlite3ext.h "$PREFIX/include/"
# configure's link probes need a real libsqlite3; mod_spatialite itself does not link it.
run_phase "build the SQLite probe library" sqlite gcc -O0 -fPIC -c sqlite-amalgamation-*/sqlite3.c -o sqlite3.o
ar rcs "$PREFIX/lib/libsqlite3.a" sqlite3.o

# Export only the entry point: GDAL loads its own GEOS into the same process, and the two must not bind each other's symbols.
# A version script rather than --exclude-libs, which would also hide the entry point: libtool links SpatiaLite itself from archives.
# libtool links with g++ and asks for the shared libstdc++ and libgcc_s; --as-needed drops them, as nothing is left for them to provide.
printf '{ global: sqlite3_modspatialite_init; local: *; };\n' > "$WORK/exports.map"
LINK_FLAGS="-static-libgcc -Wl,--as-needed -Wl,--version-script=$WORK/exports.map -Wl,-z,noexecstack -Wl,-z,relro,-z,now"

cd libspatialite-*
cp ../autoconf-*/build-aux/config.sub ../autoconf-*/build-aux/config.guess .
run_phase "configure SpatiaLite" spatialite-config ./configure \
  SQLITE3_CFLAGS="-I$PREFIX/include" SQLITE3_LIBS="-L$PREFIX/lib -lsqlite3" \
  CFLAGS="-O2 -fPIC -I$PREFIX/include" CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib $LINK_FLAGS" \
  --with-geosconfig="$PREFIX/bin/geos-config" --enable-module-only \
  --disable-epsg --disable-proj --disable-freexl --disable-libxml2 --disable-minizip --disable-rttopo --disable-gcp \
  --disable-examples --disable-static --enable-shared
run_phase "build SpatiaLite" spatialite-build make -j "$JOBS"

strip --strip-unneeded -o "$SO" src/.libs/mod_spatialite.so
# The version script hides every symbol, so look for a linked-in SQLite before stripping.
LINKED=$(nm --defined-only src/.libs/mod_spatialite.so | awk '{print $NF}')
EXPORTS=$(nm -D --defined-only "$SO" | awk '{print $NF}')
# Strong imports only: static libstdc++ leaves weak, unresolved references to libitm's hooks.
IMPORTS=$(nm -D --undefined-only "$SO" | awk '$1 == "U" {print $NF}')
NEEDED=$(readelf -d "$SO" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
STACK=$(readelf -lW "$SO" | awk '$1 == "GNU_STACK" {print $(NF - 1)}')
# Every version the loader will ask for, weak references' included.
GLIBC_FLOOR=$(readelf -VW "$SO" | grep -o 'Name: GLIBC_[0-9.]*' | cut -d_ -f2 | sort -V | tail -1)
if [[ "$EXPORTS" != sqlite3_modspatialite_init ]]; then
  echo "$SO must export only sqlite3_modspatialite_init, and exports: $(tr '\n' ' ' <<< "$EXPORTS")" >&2
  exit 1
fi
if grep -q '^sqlite3_' <<< "$IMPORTS" || grep -qx sqlite3_open_v2 <<< "$LINKED" || grep -q sqlite <<< "$NEEDED"; then
  echo "$SO links SQLite; it must call the host's through sqlite3_api" >&2
  exit 1
fi
if grep -qvE '^(libc|libm|ld-linux-[a-z0-9-]+)\.so\.[0-9]+$' <<< "$NEEDED"; then
  echo "$SO needs libraries beyond glibc: $(tr '\n' ' ' <<< "$NEEDED")" >&2
  exit 1
fi
if grep -qiE 'geos|^_Z' <<< "$IMPORTS"; then
  echo "$SO imports GEOS or C++ symbols; both must be linked in statically" >&2
  exit 1
fi
if [[ "$STACK" != RW ]]; then
  echo "$SO asks for an executable stack ($STACK)" >&2
  exit 1
fi
if [[ "$(printf '%s\n' "$GLIBC_FLOOR" "$BASE_GLIBC" | sort -V | tail -1)" != "$BASE_GLIBC" ]]; then
  echo "$SO needs glibc $GLIBC_FLOOR, newer than the image's $BASE_GLIBC" >&2
  exit 1
fi
log "checked $SO: exports only the entry point, needs $(tr '\n' ' ' <<< "$NEEDED") and glibc $GLIBC_FLOOR"

# Load it into Wolfi's GDAL, whose own GEOS shares the process, as the server image does.
# gdal depends on any libgeos_c.so.1, and apk can pick a GEOS older than the one it was built against.
GDAL_GEOS=$(apk --no-cache search -q 'geos-3*' | grep -E '^geos-3\.[0-9]+$' | sort -V | tail -1 || true)
if [[ -z "$GDAL_GEOS" ]]; then
  echo "found no geos-3.N package to install beside GDAL" >&2
  exit 1
fi
run_phase "install GDAL" gdal-install apk add --no-cache gdal-tools "$GDAL_GEOS"
SMOKE="$WORK/smoke"
mkdir "$SMOKE"
cp "$SO" "$SMOKE/mod_spatialite.so"
export OGR_SQLITE_LOAD_EXTENSIONS="$SMOKE/mod_spatialite.so"
printf '%s\n' \
  '{"type":"Feature","properties":{"ele":10},"geometry":{"type":"LineString","coordinates":[[0,0],[1,0],[1,1],[0,1],[0,0]]}}' \
  '{"type":"Feature","properties":{"ele":12},"geometry":{"type":"LineString","coordinates":[[0,0],[5,5]]}}' > "$SMOKE/contour.geojsonl"
run_phase "query with SpatiaLite" smoke-sql gdal vector sql --dialect SQLITE -i "$SMOKE/contour.geojsonl" -o "$SMOKE/measured.geojsonl" \
  --sql "SELECT ele, ST_NPoints(GEOMETRY) AS n, ST_IsClosed(GEOMETRY) AS closed,
    CASE WHEN ST_NPoints(GEOMETRY) >= 4 AND ST_IsClosed(GEOMETRY) THEN ST_Area(MakePolygon(GEOMETRY)) ELSE ST_Length(GEOMETRY) END AS m,
    spatialite_version() AS spatialite, geos_version() AS geos FROM contour"
MEASURED=$(jq -c '.properties | [.ele, .n, .closed, (.m * 1000 | round), .spatialite, (.geos | split("-")[0])]' "$SMOKE/measured.geojsonl")
EXPECTED=$(jq -c --arg spatialite "$(jq -r .spatialiteVersion "$INPUTS")" --arg geos "$(jq -r .sources.geos.file "$INPUTS" | sed 's/^geos-\(.*\)\.tar.*/\1/')" -n \
  '[10, 5, 1, 1000, $spatialite, $geos], [12, 2, 0, 7071, $spatialite, $geos]')
if [[ "$MEASURED" != "$EXPECTED" ]]; then
  printf 'SpatiaLite in GDAL returned\n%s\nnot\n%s\n' "$MEASURED" "$EXPECTED" >&2
  exit 1
fi
# make-valid and buffer run on GDAL's GEOS, the SQL steps on SpatiaLite's, all in one process.
run_phase "pipeline across both GEOS" smoke-pipeline gdal vector pipeline \
  ! read "$SMOKE/contour.geojsonl" \
  ! sql --dialect SQLITE --output-layer contour --sql "SELECT ele, MakePolygon(GEOMETRY) AS GEOMETRY FROM contour WHERE ST_IsClosed(GEOMETRY)" \
  ! make-valid ! buffer --distance 1 \
  ! sql --dialect SQLITE --sql "SELECT ele, ST_Area(GEOMETRY) AS area FROM contour" \
  ! write -f GeoJSONSeq "$SMOKE/buffered.geojsonl"
AREA=$(jq -r '.properties.area' "$SMOKE/buffered.geojsonl")
if ! jq -en --argjson area "$AREA" '$area > 8.1 and $area < 8.15' > /dev/null; then
  echo "the buffered unit square's area is $AREA, not about 5 + pi" >&2
  exit 1
fi
log "loaded into $(gdal --version | cut -d, -f1) with $GDAL_GEOS: contour values right, buffered area $AREA"

chown "$OWNER" "$SO"
rm -rf "$WORK"
log "built $SO"
