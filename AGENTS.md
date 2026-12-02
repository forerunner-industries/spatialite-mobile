Read [README.md](README.md) first: it covers what the repo publishes, how a release happens, and how to change the build.

- Merging to `main` publishes, and published releases are immutable. Change `build/` only through a PR, and confirm the PR's build run passes before merge.
- Anything that shapes a published file belongs under `build/`, so the version key covers it. Packaging or checks added to the workflow or `build.sh` wouldn't change the key, and the change would never be published.
- Run `shellcheck build.sh build/*.sh` before committing a script change; CI runs the same.
