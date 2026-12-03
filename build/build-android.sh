#!/usr/bin/env bash
# Builds $2/libmod_spatialite-$3.so (SpatiaLite + GEOS, no PROJ) for the Android ABI $3 from the sources fetch-sources.sh put in $1.
set -euo pipefail

BUILD="$(cd "$(dirname "$0")" && pwd)"
SOURCES="$(cd "$1" && pwd)"
mkdir -p "$2" && OUT="$(cd "$2" && pwd)"
INPUTS="$BUILD/build-inputs.json"
ABI="${3:?pass an ABI: $(jq -r '.androidAbis | join(", ")' "$BUILD/build-inputs.json")}"
case "$ABI" in
  arm64-v8a) TARGET=aarch64-linux-android HOST=aarch64-linux-android ;;
  armeabi-v7a) TARGET=armv7a-linux-androideabi HOST=arm-linux-androideabi ;;
  x86) TARGET=i686-linux-android HOST=i686-linux-android ;;
  x86_64) TARGET=x86_64-linux-android HOST=x86_64-linux-android ;;
  *)
    echo "unknown ABI $ABI" >&2
    exit 1
    ;;
esac
API=$(jq -r .androidApiLevel "$INPUTS")
NDK="${ANDROID_NDK_HOME:?set ANDROID_NDK_HOME to an NDK $(jq -r .androidNdk.version "$INPUTS")}"
TC="$NDK/toolchains/llvm/prebuilt/$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64/bin"
WORK="$(mktemp -d)"
PREFIX="$WORK/prefix"
PAGE_FLAGS="-Wl,-z,max-page-size=16384"
JOBS=$(getconf _NPROCESSORS_ONLN)

mkdir -p "$PREFIX/lib" "$PREFIX/include"
cd "$WORK"
tar xjf "$SOURCES/$(jq -r .sources.geos.file "$INPUTS")"
tar xzf "$SOURCES/$(jq -r .sources.spatialite.file "$INPUTS")"
tar xzf "$SOURCES/$(jq -r .sources.autoconf.file "$INPUTS")"
unzip -q "$SOURCES/$(jq -r .sources.sqlite.file "$INPUTS")"

cmake -S geos-* -B build-geos \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$API" -DANDROID_STL=c++_static \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
  -DBUILD_BENCHMARKS=OFF -DBUILD_DOCUMENTATION=OFF -DBUILD_GEOSOP=OFF \
  -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DCMAKE_INSTALL_PREFIX="$PREFIX" > geos-config.log
cmake --build build-geos -j "$JOBS" > geos-build.log
cmake --install build-geos > /dev/null

# configure links -lgeos_c alone, so make libgeos_c.a a linker script that also pulls GEOS C++, libc++ and liblog.
printf "CREATE %s\nADDLIB %s\nADDLIB %s\nSAVE\nEND\n" \
  "$PREFIX/lib/libgeos_all.a" "$PREFIX/lib/libgeos_c.a" "$PREFIX/lib/libgeos.a" | "$TC/llvm-ar" -M
echo "INPUT($PREFIX/lib/libgeos_all.a -lc++_static -lc++abi -lm -llog)" > "$PREFIX/lib/libgeos_c.a"
# bionic has pthreads in libc; libtool still asks for -lpthread.
"$TC/llvm-ar" rcs "$PREFIX/lib/libpthread.a"

# Headers only; mod_spatialite calls SQLite through the host's sqlite3_api table.
cp sqlite-amalgamation-*/sqlite3.h sqlite-amalgamation-*/sqlite3ext.h "$PREFIX/include/"
# configure's link probes need a real libsqlite3; mod_spatialite itself does not link it.
"$TC/$TARGET$API-clang" -O0 -fPIC -c sqlite-amalgamation-*/sqlite3.c -o sqlite3.o
"$TC/llvm-ar" rcs "$PREFIX/lib/libsqlite3.a" sqlite3.o

cd libspatialite-*
cp ../autoconf-*/build-aux/config.sub ../autoconf-*/build-aux/config.guess .
patch -p1 < "$BUILD/patches/android-localcharset.patch"
./configure --host="$HOST" \
  CC="$TC/$TARGET$API-clang" CXX="$TC/$TARGET$API-clang++" \
  AR="$TC/llvm-ar" RANLIB="$TC/llvm-ranlib" STRIP="$TC/llvm-strip" \
  CFLAGS="-O2 -fPIC -I$PREFIX/include" CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib $PAGE_FLAGS" \
  --with-geosconfig="$PREFIX/bin/geos-config" --enable-module-only \
  --disable-epsg --disable-proj --disable-freexl --disable-libxml2 --disable-minizip --disable-rttopo --disable-gcp \
  --disable-examples --disable-static --enable-shared > "$WORK/spatialite-config.log"
make -j "$JOBS" > "$WORK/spatialite-build.log"

SO="$OUT/libmod_spatialite-$ABI.so"
"$TC/llvm-strip" --strip-unneeded -o "$SO" src/.libs/mod_spatialite.so
EXPORTS=$("$TC/llvm-nm" -D --defined-only "$SO")
NEEDED=$("$TC/llvm-readelf" -d "$SO" | grep NEEDED)
SEGMENTS=$("$TC/llvm-readelf" -lW "$SO")
if ! grep -qw sqlite3_modspatialite_init <<< "$EXPORTS"; then
  echo "$SO doesn't export sqlite3_modspatialite_init" >&2
  exit 1
fi
if grep -qw sqlite3_open_v2 <<< "$EXPORTS" || grep -q sqlite <<< "$NEEDED"; then
  echo "$SO carries or links its own SQLite; it must use the host's" >&2
  exit 1
fi
if [[ -n "$(awk '$1 == "LOAD" && $NF != "0x4000"' <<< "$SEGMENTS")" ]]; then
  echo "$SO has LOAD segments that aren't aligned for 16 KB pages" >&2
  exit 1
fi
rm -rf "$WORK"
echo "built $SO"
