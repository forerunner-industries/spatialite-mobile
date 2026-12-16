Read [README.md](README.md) first: it covers what the repo publishes, how a release happens, and how to change the build.

- Merging to `main` publishes, and published releases are immutable. Change `build/` only through a PR, and confirm the PR's build run passes before merge.
- Anything that shapes a published file belongs under `build/`, so the version key covers it. Packaging or checks added to the workflow or `build.sh` wouldn't change the key, and the change would never be published.
- `build/build-inputs.json` is the one registry of platforms, targets and their inputs; `build.sh`, the platform scripts and the workflow all read it, and `build/common.sh` holds what platforms share (logging, the GEOS and SpatiaLite steps, the output checks, the release notes and pin). Add a target, flag or check there rather than in one platform's script or the workflow.
- The Linux image's glibc is the oldest the published Linux files load on, so change `platforms.linux.image` only to another `cgr.dev/chainguard/wolfi-base` digest, with `glibc` set to its version.
- Run `shellcheck build.sh build/*.sh` before committing a script change; CI runs the same.
