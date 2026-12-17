# spatialite-mobile

Prebuilt [SpatiaLite](https://www.gaia-gis.it/fossil/libspatialite) binaries for iOS and Android apps, built reproducibly from pinned sources.

Each [release](https://github.com/forerunner-industries/spatialite-mobile/releases) holds SpatiaLite with [GEOS](https://libgeos.org), compiled as a SQLite loadable extension:

| File                               | Platform                                     |
| ---------------------------------- | -------------------------------------------- |
| `mod_spatialite.xcframework.zip`   | iOS arm64 device, arm64 and x86_64 simulator |
| `libmod_spatialite-arm64-v8a.so`   | Android arm64-v8a                            |
| `libmod_spatialite-armeabi-v7a.so` | Android armeabi-v7a                          |
| `libmod_spatialite-x86.so`         | Android x86                                  |
| `libmod_spatialite-x86_64.so`      | Android x86_64                               |

Releases also carry the exact upstream source archives they were built from. The release notes list the input versions, the Xcode that built the iOS framework, and a `pin.json` block with each binary's sha256, the Android ones keyed by ABI.

## What your app needs

- **A SQLite that can load an extension.** The extension doesn't link SQLite; it calls the SQLite that loads it, through the function table SQLite hands it at init. Your app either loads the file (`sqlite3_load_extension`) or registers `sqlite3_modspatialite_init` itself. Android's built-in `android.database.sqlite` can't load extensions, so Android apps need a bundled SQLite such as [op-sqlite](https://github.com/OP-Engineering/op-sqlite) or [sqlite-android](https://github.com/requery/sqlite-android).
- **A reasonably recent SQLite.** The extension is built against the SQLite 3.53.4 headers. A host SQLite much older than that may lack functions the extension calls.
- **iOS 18.0 or later; Android API 31 or later.** Devices run arm64, and the simulator build covers arm64 and x86_64, so it runs on Intel Macs and links into builds for every simulator architecture. Android has a build for each of its four ABIs.
- **No PROJ.** SpatiaLite is built without PROJ, RTTOPO, libxml2 or FreeXL (and without iconv on iOS), so the functions that need them (coordinate reprojection among them) aren't available.
- **WGS84 coordinate systems only.** The full EPSG dataset is left out, so a new database's `spatial_ref_sys` holds the 129 WGS84 definitions (4326 and the UTM zones). Creating spatial metadata with any other SRID fails.

## Using a release

Download a file from its release URL:

```sh
curl -fLO https://github.com/forerunner-industries/spatialite-mobile/releases/download/<tag>/libmod_spatialite-arm64-v8a.so
```

Check it against the release with the [GitHub CLI](https://cli.github.com):

```sh
gh release verify-asset <tag> libmod_spatialite-arm64-v8a.so --repo forerunner-industries/spatialite-mobile
```

Or compare its sha256 with the `pin.json` in the release notes.

- **iOS:** unzip `mod_spatialite.xcframework.zip` and add `mod_spatialite.xcframework` to your app as an embedded framework.
- **Android:** put each ABI's file in your app's `jniLibs/<abi>/`, renamed to `libmod_spatialite.so`. Leave out the ABIs your app doesn't build for.

Releases are immutable: once published, a release's files and tag never change.

## Building locally

CI publishes every release; local builds are for working on the build itself.

```sh
brew install cmake
./build.sh ios       # writes out/mod_spatialite.xcframework.zip
./build.sh android   # writes out/libmod_spatialite-<abi>.so for every ABI
./build.sh android out x86_64   # or just one
```

- **iOS** needs macOS with Xcode.
- **Android** uses the NDK in `ANDROID_NDK_HOME`, which must be 27.1.12297006 (r27b); Android Studio installs it under `~/Library/Android/sdk/ndk/27.1.12297006`. On Linux, when `ANDROID_NDK_HOME` doesn't hold that NDK, the script downloads it into `sources/` once.

`build.sh` downloads the upstream sources into `sources/`, checks their sha256s, and runs the platform's script in `build/` for each of the platform's targets. The scripts share `build/common.sh`, which logs each phase's start, finish and a progress line a minute, and checks each binary before finishing: it must export only `sqlite3_modspatialite_init` and must not carry or link its own SQLite. A platform adds its own checks, such as Android's 16 KB page alignment.

## How a release is published

The **Build and publish** workflow runs on every PR and every push to `main`. It builds each target in `build/build-inputs.json` in its own job, on the target's runner. Each platform has a check named after it, such as `android`, that passes once all its targets have:

- **On a PR** that changes `build/`, `build.sh` or the workflow, it builds every target without publishing. Draft PRs skip the build until they're marked ready for review. Download the binaries from the run's artifacts to try them.
- **On `main`**, it works out the version key, and if no release has that tag yet, it builds every target and publishes them.

The version key is the SpatiaLite version plus a hash of the files under `build/`, for example `5.1.0-a1b2c3d4e5f6`. That key is the release tag.

## Changing the build

Every change under `build/` produces a new version key, and merging it publishes a new release. To change an input (a source version, the NDK, a deployment target, a configure flag, a target or its runner), edit `build/build-inputs.json`, and update the sha256 to match the new file.

`build-inputs.json` is the registry everything reads: the sources, the GEOS and SpatiaLite flags every platform shares, and under `platforms` each platform's inputs and its `targets`. A target's fields override its platform's, and each target is one CI job that builds one release file (`file`, with `{target}` filled in). The release notes and the `pin.json` come from it as well: each platform writes its sha256 under `pin`, keyed by target when `pinByTarget` is set. To add a platform, add it there and write `build/build-<platform>.sh`, which takes the sources folder, the output folder and a target.

A published release can't be replaced: its tag is never reused, even after the release is deleted. To fix a bad release, merge the change under `build/` that fixes it, which publishes under a new key.

The runner images (`macos-26`, `ubuntu-24.04`) are in the registry, so changing one produces a new key. A runner image upgrading Xcode in place doesn't, so it only shows up in a release once something under `build/` changes too.

## License

The scripts in this repository are MIT-licensed; see [LICENSE](LICENSE). The binaries we publish are built from SpatiaLite (MPL 1.1, GPL 2.0 or later, or LGPL 2.1 or later) and GEOS (LGPL 2.1 or later), and those licenses apply to them. Each release carries the corresponding source archives.
