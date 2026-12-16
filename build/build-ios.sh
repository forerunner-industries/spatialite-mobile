#!/usr/bin/env bash
# Builds $2/mod_spatialite.xcframework.zip (SpatiaLite + GEOS, no PROJ, no iconv) from the sources fetch-sources.sh put in $1,
# one framework per SDK from the slices in build-inputs.json (device arm64; simulator arm64 and x86_64).
set -euo pipefail

BUILD="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=build/common.sh
source "$BUILD/common.sh"
SOURCES="$(cd "$1" && pwd)"
mkdir -p "$2" && OUT="$(cd "$2" && pwd)"
PLATFORM=ios
TARGET="${3:-xcframework}"
MIN_IOS=$(target_input .deploymentTarget)
SPATIALITE_VERSION=$(jq -r .spatialiteVersion "$INPUTS")
FILE=$(target_input .file)
WORK="$(mktemp -d)"
log "building $FILE with $(xcodebuild -version | head -1), $JOBS jobs a slice"

unpack_sources "$SOURCES"

# Mach-O implementations of the checks' symbol lookups.
exported_symbols() { nm -gU "$SO" | awk '{print $3}' | sed 's/^_//'; }
imported_symbols() { nm -u "$SO" | sed 's/^_//'; }
defined_symbols() { nm -U "$UNSTRIPPED" | awk '{print $3}' | sed 's/^_//'; }
needed_libraries() { otool -L "$SO" | tail -n +2 | awk '{print $1}'; }

build_slice() {
  PHASE_DIR="$1"
  local sdk arch environment target prefix sysroot
  sdk=$(target_input ".slices[\"$PHASE_DIR\"].sdk")
  arch=$(target_input ".slices[\"$PHASE_DIR\"].arch")
  environment=$(target_input ".slices[\"$PHASE_DIR\"].environment // empty")
  target="$arch-apple-ios$MIN_IOS${environment:+-$environment}"
  prefix="$WORK/$PHASE_DIR/prefix"
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  mkdir -p "$prefix/include" "$prefix/lib"

  build_geos "$prefix" -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sysroot" -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" -DCMAKE_C_FLAGS="-target $target" -DCMAKE_CXX_FLAGS="-target $target"
  # One archive so configure's bare -lgeos_c probe resolves the C++ symbols too.
  libtool -static -o "$prefix/lib/libgeos_all.a" "$prefix/lib/libgeos_c.a" "$prefix/lib/libgeos.a" 2> /dev/null
  mv "$prefix/lib/libgeos_all.a" "$prefix/lib/libgeos_c.a"
  rm "$prefix/lib/libgeos.a"
  cp "$WORK"/src/sqlite-amalgamation-*/sqlite3.h "$WORK"/src/sqlite-amalgamation-*/sqlite3ext.h "$prefix/include/"

  local cc="xcrun --sdk $sdk clang -target $target -isysroot $sysroot"
  local host="$arch-apple-darwin"
  [ "$arch" = arm64 ] && host=aarch64-apple-darwin
  configure_spatialite "$prefix" --host="$host" \
    CC="$cc" CXX="xcrun --sdk $sdk clang++ -target $target -isysroot $sysroot" \
    CFLAGS="-O2 -fPIC -I$prefix/include" CPPFLAGS="-I$prefix/include" \
    LDFLAGS="-L$prefix/lib -lc++"
  run_phase "build SpatiaLite" spatialite-build make -j "$JOBS"

  local framework="$WORK/$PHASE_DIR/mod_spatialite.framework"
  mkdir -p "$framework"
  # libtool links a flat-namespace MH_BUNDLE with undefined symbols suppressed; an iOS framework needs a real dylib.
  local archives=()
  for archive in src/*/.libs/*.a; do [[ "$(basename "$archive")" == lib* ]] && continue; archives+=("-Wl,-force_load,$archive"); done
  UNSTRIPPED="$WORK/$PHASE_DIR/mod_spatialite"
  SO="$framework/mod_spatialite"
  $cc -dynamiclib -O2 -o "$UNSTRIPPED" src/versioninfo/.libs/mod_spatialite_la-version.o "${archives[@]}" \
    -L"$prefix/lib" -lgeos_c -lc++ -lz -lm \
    -Wl,-exported_symbol,"_$ENTRY_POINT" \
    -install_name @rpath/mod_spatialite.framework/mod_spatialite
  strip -x -o "$SO" "$UNSTRIPPED"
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
  run_checks
}

SLICES=$(target_input '.slices | keys_unsorted[]')
pids=()
for slice in $SLICES; do
  build_slice "$slice" &
  pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done

# One framework per SDK, its slices' binaries merged with lipo.
frameworks=()
for sdk in $(target_input '[.slices[].sdk] | unique[]'); do
  slices=$(target_input "[.slices | to_entries[] | select(.value.sdk == \"$sdk\") | .key][]")
  first=$(head -1 <<< "$slices")
  mkdir -p "$WORK/$sdk"
  cp -R "$WORK/$first/mod_spatialite.framework" "$WORK/$sdk/"
  binaries=()
  for slice in $slices; do binaries+=("$WORK/$slice/mod_spatialite.framework/mod_spatialite"); done
  lipo -create "${binaries[@]}" -output "$WORK/$sdk/mod_spatialite.framework/mod_spatialite"
  frameworks+=(-framework "$WORK/$sdk/mod_spatialite.framework")
done

xcodebuild -create-xcframework "${frameworks[@]}" -output "$WORK/mod_spatialite.xcframework" > /dev/null
rm -f "$OUT/$FILE"
ditto -c -k --norsrc --noextattr --noacl --keepParent "$WORK/mod_spatialite.xcframework" "$OUT/$FILE"
record_toolchain "$FILE" "$(xcodebuild -version | tr '\n' ' ' | sed 's/ *$//')"
rm -rf "$WORK"
log "built $OUT/$FILE"
