# Sourced by build.sh, each build-<platform>.sh and the workflow: registry lookups, progress logging, the build steps every platform shares, the output checks and the release notes.
# shellcheck shell=bash

INPUTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/build-inputs.json"

# target($p; $t): target $t of platform $p as one object, its fields over the platform's, with platform, target and file filled in.
# shellcheck disable=SC2016
REGISTRY_JQ='
def target($p; $t):
  .platforms[$p] as $platform
  | if ($platform.targets // {}) | has($t) | not then error("no target \($t) for platform \($p)") else . end
  | ($platform | del(.targets)) + $platform.targets[$t] + {platform: $p, target: $t}
  | .file |= gsub("\\{target\\}"; $t);
def targets: . as $inputs | [.platforms | to_entries[] | .key as $p | .value.targets | keys_unsorted[] | . as $t | $inputs | target($p; $t)];
def fill($values): reduce ($values | paths(scalars)) as $path (.; gsub("\\{" + ($path | map(tostring) | join(".")) + "\\}"; $values | getpath($path) | tostring));
'

platforms() { jq -r '.platforms | keys_unsorted[]' "$INPUTS"; }
platform_targets() { jq -r --arg p "$1" '.platforms[$p].targets | keys_unsorted[]' "$INPUTS"; }
# Prints every target as {platform, target, runner, file}, one per CI job.
ci_targets() { jq -c "$REGISTRY_JQ"' targets | map({platform, target, runner, file})' "$INPUTS"; }
# Prints field $1 (a jq path such as .ndk.version) of $PLATFORM's target $TARGET.
# shellcheck disable=SC2153
target_input() { jq -r --arg p "$PLATFORM" --arg t "$TARGET" "$REGISTRY_JQ"' target($p; $t) | '"$1" "$INPUTS"; }
# Prints the registry-ordered source files that platform $1 builds from.
platform_sources() { jq -r --arg p "$1" '.sources[] | select(.platforms == null or (.platforms | index($p))) | .file' "$INPUTS"; }

log() { printf '[%3dm%02ds] %s\n' $((SECONDS / 60)) $((SECONDS % 60)) "$*"; }

free_mb() {
  if [[ -r /proc/meminfo ]]; then
    awk '/MemAvailable/ {print int($2 / 1024)}' /proc/meminfo
  else
    vm_stat | awk '/page size of/ {size = $8} /Pages (free|inactive|speculative)/ {pages += $NF} END {print int(pages * size / 1048576)}'
  fi
}

# GEOS's C++ needs about 1 GB a compiler process.
CPUS=$(getconf _NPROCESSORS_ONLN 2> /dev/null || nproc)
JOBS=$(($(free_mb) / 1024))
JOBS=$((JOBS < 1 ? 1 : JOBS > CPUS ? CPUS : JOBS))

# Runs "$@" with its output in $WORK/$PHASE_DIR/$2.log, and logs its start, its finish and a line a minute while it runs.
# A script building several slices at once sets PHASE_DIR to the slice's name in each.
run_phase() {
  local name="${PHASE_DIR:+$PHASE_DIR: }$1" logfile="$WORK/${PHASE_DIR:-.}/$2.log" start=$SECONDS next=$((SECONDS + 60)) pid status=0 pct elapsed
  shift 2
  mkdir -p "$(dirname "$logfile")"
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
        log "$name: ${elapsed}s elapsed, $(wc -l < "$logfile" | tr -d ' ') log lines, $(free_mb) MB free"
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

# Unpacks every source $PLATFORM builds from, as fetch-sources.sh put them in $1, into $WORK/src.
unpack_sources() {
  local file
  mkdir -p "$WORK/src"
  for file in $(platform_sources "$PLATFORM"); do
    case "$file" in
      *.zip) unzip -q "$1/$file" -d "$WORK/src" ;;
      *) tar xf "$1/$file" -C "$WORK/src" ;;
    esac
  done
}

# Builds GEOS in $WORK/$PHASE_DIR/build-geos and installs it into $1, passing the rest to cmake.
build_geos() {
  local prefix="$1" build="$WORK/${PHASE_DIR:-.}/build-geos"
  shift
  # shellcheck disable=SC2046
  run_phase "configure GEOS" geos-config cmake -S "$(echo "$WORK"/src/geos-*)" -B "$build" $(jq -r '.geosCmakeFlags[]' "$INPUTS") \
    -DCMAKE_INSTALL_PREFIX="$prefix" "$@"
  run_phase "build GEOS" geos-build cmake --build "$build" -j "$JOBS"
  run_phase "install GEOS" geos-install cmake --install "$build"
}

# configure links -lgeos_c alone, so make $1/lib/libgeos_c.a a linker script that also pulls GEOS C++ and the libraries in $3...; $2 is the ar to merge with.
link_geos_statically() {
  local prefix="$1" ar="$2"
  shift 2
  printf "CREATE %s\nADDLIB %s\nADDLIB %s\nSAVE\nEND\n" \
    "$prefix/lib/libgeos_all.a" "$prefix/lib/libgeos_c.a" "$prefix/lib/libgeos.a" | "$ar" -M
  echo "INPUT($prefix/lib/libgeos_all.a $*)" > "$prefix/lib/libgeos_c.a"
}

# Copies the SQLite headers into $1/include, and builds $1/lib/libsqlite3.a with the compiler $2 and ar $3.
# Headers only for mod_spatialite, which calls SQLite through the host's sqlite3_api table; configure's link probes need a real libsqlite3.
add_sqlite() {
  local amalgamation
  amalgamation="$(echo "$WORK"/src/sqlite-amalgamation-*)"
  cp "$amalgamation/sqlite3.h" "$amalgamation/sqlite3ext.h" "$1/include/"
  # shellcheck disable=SC2086
  run_phase "build the SQLite probe library" sqlite $2 -O0 -fPIC -c "$amalgamation/sqlite3.c" -o "$WORK/sqlite3.o"
  "$3" rcs "$1/lib/libsqlite3.a" "$WORK/sqlite3.o"
}

# Copies the SpatiaLite source to $WORK/$PHASE_DIR/spatialite, cds there, applies $PLATFORM's patches from build/patches,
# and configures it against the GEOS in $1 with the registry's flags for $PLATFORM and the rest of the arguments.
configure_spatialite() {
  local prefix="$1" dir="$WORK/${PHASE_DIR:-.}/spatialite"
  shift
  mkdir -p "$(dirname "$dir")"
  cp -R "$(echo "$WORK"/src/libspatialite-*)" "$dir"
  cd "$dir" || exit
  cp "$(echo "$WORK"/src/autoconf-*/build-aux)"/config.{sub,guess} .
  local patch
  for patch in $(jq -r --arg p "$PLATFORM" '(.platforms[$p].patches // [])[]' "$INPUTS"); do
    patch -p1 < "$(dirname "$INPUTS")/patches/$patch" > /dev/null
  done
  # shellcheck disable=SC2046
  run_phase "configure SpatiaLite" spatialite-config ./configure --with-geosconfig="$prefix/bin/geos-config" \
    $(jq -r --arg p "$PLATFORM" '.spatialiteConfigureFlags[], (.platforms[$p].configureFlags // [])[]' "$INPUTS") "$@"
}

# The entry point every build exports, and nothing else.
ENTRY_POINT=sqlite3_modspatialite_init

# Writes $WORK/exports.map, an ELF version script that exports only the entry point.
# A version script rather than --exclude-libs, which would also hide the entry point: libtool links SpatiaLite itself from archives.
write_exports_map() { printf '{ global: %s; local: *; };\n' "$ENTRY_POINT" > "$WORK/exports.map"; }

fail() {
  echo "$SO: $*" >&2
  exit 1
}

# Every output must pass these. A platform script sets SO (the finished binary) and UNSTRIPPED, defines exported_symbols, imported_symbols,
# defined_symbols (of UNSTRIPPED) and needed_libraries, and appends its own checks: ELF_CHECKS for an ELF library, or others.
CHECKS=(check_exports check_no_sqlite)
check_exports() {
  local exports
  exports=$(exported_symbols)
  [[ "$exports" == "$ENTRY_POINT" ]] || fail "must export only $ENTRY_POINT, and exports $(tr '\n' ' ' <<< "$exports")"
}
# The version script or exported-symbol list hides every other symbol, so look for a linked-in SQLite before stripping.
# Each check greps captured output: with pipefail, grep -q exiting at its first match can fail the producer, so a piped check would pass.
check_no_sqlite() {
  if grep -qx sqlite3_open_v2 <<< "$(defined_symbols)" || grep -q '^sqlite3_' <<< "$(imported_symbols)" || grep -q sqlite <<< "$(needed_libraries)"; then
    fail "carries or links its own SQLite; it must use the host's"
  fi
}
run_checks() {
  local check
  for check in "${CHECKS[@]}"; do "$check"; done
  log "checked $SO: ${CHECKS[*]}"
}

# ELF implementations, with NM and READELF set to the platform's tools.
exported_symbols() { "$NM" -D --defined-only "$SO" | awk '{print $NF}'; }
# Strong imports only: a static C++ runtime leaves weak, unresolved references to optional hooks.
imported_symbols() { "$NM" -D --undefined-only "$SO" | awk '$1 == "U" {print $NF}'; }
defined_symbols() { "$NM" --defined-only "$UNSTRIPPED" | awk '{print $NF}'; }
needed_libraries() { "$READELF" -d "$SO" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; }

# shellcheck disable=SC2034 # read by the ELF platforms
ELF_CHECKS=(check_static_geos check_stack)
check_static_geos() {
  if grep -qiE 'geos|^_Z' <<< "$(imported_symbols)"; then
    fail "imports GEOS or C++ symbols; both must be linked in statically"
  fi
}
check_stack() {
  local flags
  flags=$("$READELF" -lW "$SO" | awk '$1 == "GNU_STACK" {print $(NF - 1)}')
  [[ "$flags" == RW ]] || fail "asks for an executable stack ($flags)"
}

# Runs each case in build/smoke-tests.json through the function $1, which takes the case, the GeoJSONSeq input it writes as the
# case's layer, and the GeoJSONSeq to write. The output's properties must match the case's expect, row by row: a value, a string
# naming an environment variable ("$GEOS_VERSION"), {approx, within} or {startsWith}.
run_smoke_tests() {
  local runner="$1" count i smoke name dir actual
  count=$(jq length "$(dirname "$INPUTS")/smoke-tests.json")
  for ((i = 0; i < count; i++)); do
    smoke=$(jq -c ".[$i]" "$(dirname "$INPUTS")/smoke-tests.json")
    name=$(jq -r .name <<< "$smoke")
    dir="$WORK/smoke/$i"
    mkdir -p "$dir"
    jq -c '.input[]' <<< "$smoke" > "$dir/$(jq -r .layer <<< "$smoke").geojsonl"
    run_phase "smoke test: $name" "smoke/$i/run" "$runner" "$smoke" "$dir/$(jq -r .layer <<< "$smoke").geojsonl" "$dir/out.geojsonl"
    actual=$(jq -sc 'map(.properties)' "$dir/out.geojsonl")
    if ! jq -e --argjson actual "$actual" '
      def resolve: if type == "string" and startswith("$") then $ENV[.[1:]] else . end;
      def matches($want):
        if ($want | type) != "object" then . == ($want | resolve)
        elif $want | has("approx") then type == "number" and ((. - $want.approx) | fabs) <= $want.within
        else type == "string" and startswith($want.startsWith | resolve) end;
      (.expect | length) == ($actual | length)
      and all(range(.expect | length) as $row | .expect[$row] | to_entries[] | . as $field | $actual[$row][$field.key] | matches($field.value); .)' \
      <<< "$smoke" > /dev/null; then
      fail "smoke test '$name' returned $actual, not $(jq -c .expect <<< "$smoke")"
    fi
  done
}

# Records the toolchain that built $OUT/$1, for the release notes.
record_toolchain() { echo "$2" > "$OUT/$1.toolchain"; }

# Prints the files the release attaches from $1.
release_files() { jq -r "$REGISTRY_JQ"' targets[].file' "$INPUTS" | sed "s|^|$1/|"; }

# Prints {file: {sha256, toolchain}} for the release files in $1.
built_files() {
  local path
  for path in $(release_files "$1"); do
    jq -n --arg file "$(basename "$path")" --arg sha256 "$(shasum -a 256 "$path" | cut -d' ' -f1)" --arg toolchain "$(cat "$path.toolchain")" \
      '{($file): {$sha256, $toolchain}}'
  done | jq -s add
}

# Prints the release notes for the files in $1, built from commit $3, publishing version $2. The pin.json holds each platform's
# sha256 under its pin key, or when pinByTarget an object of them keyed by target.
release_notes() {
  jq -r --arg version "$2" --arg commit "$3" --argjson built "$(built_files "$1")" "$REGISTRY_JQ"'
    targets as $targets
    | ($targets | reduce .[] as $t ({$version}; if $t.pinByTarget then .[$t.pin][$t.target] = $built[$t.file].sha256 else .[$t.pin] = $built[$t.file].sha256 end)) as $pin
    | "SpatiaLite \(.spatialiteVersion) with GEOS, as a SQLite loadable extension. Built from commit \($commit).",
      "",
      (.platforms | to_entries[] | .key as $p | .value as $platform | [$targets[] | select(.platform == $p)] as $own
        | "- \($platform.name): \($own | map("`\(.file)`") | join(", ")), \($platform.notes | fill($platform)), built with \($built[$own[0].file].toolchain)"),
      "- Sources: \([.sources[].file | "`\(.)`"] | join(", "))",
      "",
      "Pin:",
      "",
      "```json",
      $pin,
      "```"' "$INPUTS"
}
