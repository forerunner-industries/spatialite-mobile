#!/usr/bin/env bash
# Builds $2/libmod_spatialite-$3.so (SpatiaLite + GEOS, no PROJ) for the Android ABI $3 from the sources fetch-sources.sh put in $1.
set -euo pipefail

BUILD="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=build/common.sh
source "$BUILD/common.sh"
SOURCES="$(cd "$1" && pwd)"
mkdir -p "$2" && OUT="$(cd "$2" && pwd)"
PLATFORM=android
TARGET="${3:?pass an ABI: $(platform_targets android | paste -sd ' ' -)}"
TRIPLE=$(target_input .triple)
API=$(target_input .apiLevel)
NDK_VERSION=$(target_input .ndk.version)
WORK="$(mktemp -d)"
PREFIX="$WORK/prefix"
FILE=$(target_input .file)
SO="$OUT/$FILE"
UNSTRIPPED="$WORK/mod_spatialite.so"

# Use ANDROID_NDK_HOME only when it holds the registry's NDK (CI runners set it to their own); otherwise fetch that NDK into the sources folder once.
NDK="${ANDROID_NDK_HOME:-}"
if [[ "$(sed -n 's/^Pkg.Revision *= *//p' "$NDK/source.properties" 2> /dev/null)" != "$NDK_VERSION" ]]; then
  NDK="$SOURCES/android-ndk-$NDK_VERSION"
fi
if [[ ! -d "$NDK" && "$(uname -s)" != Linux ]]; then
  echo "set ANDROID_NDK_HOME to NDK $NDK_VERSION; the registry's download is the Linux one" >&2
  exit 1
fi
if [[ ! -d "$NDK" ]]; then
  run_phase "download NDK $NDK_VERSION" ndk-download curl -fsSL "$(target_input .ndk.url)" -o "$WORK/ndk.zip"
  echo "$(target_input .ndk.sha256)  $WORK/ndk.zip" | shasum -a 256 -c --quiet
  run_phase "unpack NDK $NDK_VERSION" ndk-unpack unzip -q "$WORK/ndk.zip" -d "$WORK/ndk"
  mv "$WORK"/ndk/android-ndk-* "$NDK"
  rm -rf "$WORK/ndk.zip" "$WORK/ndk"
fi
TC="$NDK/toolchains/llvm/prebuilt/$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64/bin"
NM="$TC/llvm-nm"
READELF="$TC/llvm-readelf"
log "building $FILE with NDK $NDK_VERSION, $JOBS jobs"

mkdir -p "$PREFIX/lib" "$PREFIX/include"
unpack_sources "$SOURCES"
build_geos "$PREFIX" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI="$TARGET" -DANDROID_PLATFORM="android-$API" -DANDROID_STL=c++_static
link_geos_statically "$PREFIX" "$TC/llvm-ar" -lc++_static -lc++abi -lm -llog
# bionic has pthreads in libc; libtool still asks for -lpthread.
"$TC/llvm-ar" rcs "$PREFIX/lib/libpthread.a"
add_sqlite "$PREFIX" "$TC/$TRIPLE$API-clang" "$TC/llvm-ar"

write_exports_map
# lld refuses a version script naming a symbol its input lacks, which every configure probe does.
configure_spatialite "$PREFIX" --host="$(target_input .host)" \
  CC="$TC/$TRIPLE$API-clang" CXX="$TC/$TRIPLE$API-clang++" \
  AR="$TC/llvm-ar" RANLIB="$TC/llvm-ranlib" STRIP="$TC/llvm-strip" \
  CFLAGS="-O2 -fPIC -I$PREFIX/include" CPPFLAGS="-I$PREFIX/include" \
  LDFLAGS="-L$PREFIX/lib -Wl,-z,max-page-size=16384 -Wl,--version-script=$WORK/exports.map -Wl,--undefined-version"
run_phase "build SpatiaLite" spatialite-build make -j "$JOBS"

cp src/.libs/mod_spatialite.so "$UNSTRIPPED"
"$TC/llvm-strip" --strip-unneeded -o "$SO" "$UNSTRIPPED"
check_16k_pages() {
  if [[ -n "$("$READELF" -lW "$SO" | awk '$1 == "LOAD" && $NF != "0x4000"')" ]]; then
    fail "has LOAD segments that aren't aligned for 16 KB pages"
  fi
}
CHECKS+=("${ELF_CHECKS[@]}" check_16k_pages)
run_checks
record_toolchain "$FILE" "NDK $NDK_VERSION"
rm -rf "$WORK"
log "built $SO"
