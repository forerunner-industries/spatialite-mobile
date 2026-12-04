#!/usr/bin/env bash
# Builds $2/mod_spatialite.xcframework.zip (SpatiaLite + GEOS, no PROJ, no iconv) for iOS device (arm64) and simulator (arm64 and x86_64) from the sources fetch-sources.sh put in $1.
set -euo pipefail

BUILD="$(cd "$(dirname "$0")" && pwd)"
SOURCES="$(cd "$1" && pwd)"
mkdir -p "$2" && OUT="$(cd "$2" && pwd)"
INPUTS="$BUILD/build-inputs.json"
MIN_IOS=$(jq -r .iosDeploymentTarget "$INPUTS")
SPATIALITE_VERSION=$(jq -r .spatialiteVersion "$INPUTS")
WORK="$(mktemp -d)"
JOBS=$(getconf _NPROCESSORS_ONLN)

mkdir -p "$WORK/src"
cd "$WORK/src"
tar xjf "$SOURCES/$(jq -r .sources.geos.file "$INPUTS")"
tar xzf "$SOURCES/$(jq -r .sources.autoconf.file "$INPUTS")"
unzip -q "$SOURCES/$(jq -r .sources.sqlite.file "$INPUTS")"
GEOS_SRC="$(echo "$WORK"/src/geos-*)"
CONFIG_AUX="$(echo "$WORK"/src/autoconf-*/build-aux)"
SQLITE_HEADERS="$(echo "$WORK"/src/sqlite-amalgamation-*)"

build_slice() {
  local name="$1" sdk="$2" arch="$3" target="$4"
  local prefix="$WORK/$name/prefix"
  local sysroot
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  mkdir -p "$prefix/include" "$prefix/lib"

  cmake -S "$GEOS_SRC" -B "$WORK/$name/build-geos" -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sysroot" -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_C_FLAGS="-target $target" -DCMAKE_CXX_FLAGS="-target $target" \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
    -DBUILD_BENCHMARKS=OFF -DBUILD_DOCUMENTATION=OFF -DBUILD_GEOSOP=OFF \
    -DCMAKE_INSTALL_PREFIX="$prefix" > "$WORK/$name/geos-config.log"
  cmake --build "$WORK/$name/build-geos" -j "$JOBS" > "$WORK/$name/geos-build.log"
  cmake --install "$WORK/$name/build-geos" > /dev/null
  # One archive so configure's bare -lgeos_c probe resolves the C++ symbols too.
  libtool -static -o "$prefix/lib/libgeos_all.a" "$prefix/lib/libgeos_c.a" "$prefix/lib/libgeos.a" 2> /dev/null
  mv "$prefix/lib/libgeos_all.a" "$prefix/lib/libgeos_c.a"
  rm "$prefix/lib/libgeos.a"
  cp "$SQLITE_HEADERS/sqlite3.h" "$SQLITE_HEADERS/sqlite3ext.h" "$prefix/include/"

  mkdir -p "$WORK/$name/spatialite"
  tar xzf "$SOURCES/$(jq -r .sources.spatialite.file "$INPUTS")" -C "$WORK/$name/spatialite" --strip-components 1
  cd "$WORK/$name/spatialite"
  cp "$CONFIG_AUX/config.sub" "$CONFIG_AUX/config.guess" .
  local cc="xcrun --sdk $sdk clang -target $target -isysroot $sysroot"
  local host="$arch-apple-darwin"
  [ "$arch" = arm64 ] && host=aarch64-apple-darwin
  ./configure --host="$host" \
    CC="$cc" CXX="xcrun --sdk $sdk clang++ -target $target -isysroot $sysroot" \
    CFLAGS="-O2 -fPIC -I$prefix/include" CPPFLAGS="-I$prefix/include" \
    LDFLAGS="-L$prefix/lib -lc++" \
    --with-geosconfig="$prefix/bin/geos-config" --enable-module-only \
    --disable-epsg --disable-proj --disable-iconv --disable-freexl --disable-libxml2 --disable-minizip --disable-rttopo --disable-gcp \
    --disable-examples --disable-static --enable-shared > "$WORK/$name/spatialite-config.log"
  make -j "$JOBS" > "$WORK/$name/spatialite-build.log"

  local framework="$WORK/$name/mod_spatialite.framework"
  mkdir -p "$framework"
  # libtool links a flat-namespace MH_BUNDLE with undefined symbols suppressed; an iOS framework needs a real dylib.
  local archives=()
  for archive in src/*/.libs/*.a; do [[ "$(basename "$archive")" == lib* ]] && continue; archives+=("-Wl,-force_load,$archive"); done
  $cc -dynamiclib -O2 -o "$framework/mod_spatialite" src/versioninfo/.libs/mod_spatialite_la-version.o "${archives[@]}" \
    -L"$prefix/lib" -lgeos_c -lc++ -lz -lm \
    -Wl,-exported_symbol,_sqlite3_modspatialite_init \
    -install_name @rpath/mod_spatialite.framework/mod_spatialite
  strip -x "$framework/mod_spatialite"
  local platform=iPhoneOS
  [ "$sdk" = iphonesimulator ] && platform=iPhoneSimulator
  cat > "$framework/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>mod_spatialite</string>
  <key>CFBundleIdentifier</key><string>com.forerunner.modspatialite</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>mod_spatialite</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$SPATIALITE_VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$platform</string></array>
  <key>MinimumOSVersion</key><string>$MIN_IOS</string>
</dict>
</plist>
PLIST
  local exports
  exports=$(nm -gU "$framework/mod_spatialite" | awk '{print $3}')
  if [[ "$exports" != "_sqlite3_modspatialite_init" ]]; then
    echo "$name exports $(echo "$exports" | tr '\n' ' '), expected only _sqlite3_modspatialite_init" >&2
    exit 1
  fi
  if otool -L "$framework/mod_spatialite" | grep -q sqlite; then
    echo "$name links a SQLite library; it must use the host's" >&2
    exit 1
  fi
}

build_slice device iphoneos arm64 "arm64-apple-ios$MIN_IOS" &
device=$!
build_slice simulator-arm64 iphonesimulator arm64 "arm64-apple-ios$MIN_IOS-simulator" &
simulator_arm64=$!
build_slice simulator-x86_64 iphonesimulator x86_64 "x86_64-apple-ios$MIN_IOS-simulator" &
simulator_x86_64=$!
wait "$device"
wait "$simulator_arm64"
wait "$simulator_x86_64"

mkdir -p "$WORK/simulator"
cp -R "$WORK/simulator-arm64/mod_spatialite.framework" "$WORK/simulator/"
lipo -create "$WORK/simulator-arm64/mod_spatialite.framework/mod_spatialite" "$WORK/simulator-x86_64/mod_spatialite.framework/mod_spatialite" \
  -output "$WORK/simulator/mod_spatialite.framework/mod_spatialite"

xcodebuild -create-xcframework \
  -framework "$WORK/device/mod_spatialite.framework" \
  -framework "$WORK/simulator/mod_spatialite.framework" \
  -output "$WORK/mod_spatialite.xcframework" > /dev/null
rm -f "$OUT/mod_spatialite.xcframework.zip"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$WORK/mod_spatialite.xcframework" "$OUT/mod_spatialite.xcframework.zip"
rm -rf "$WORK"
echo "built $OUT/mod_spatialite.xcframework.zip"
