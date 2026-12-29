# Changelog

All notable changes to shed are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `shed zig` mounts a private overlay view of Zig's global cache under `$SHED_CACHE_DIR/global/v1` on Linux, so concurrent builds share compiled global-cache outputs without waiting on manifest locks. `SHED_GLOBAL_CACHE=off` disables it. Seeding uses reflink only; when reflink is unsupported, the shared and tool layers start empty instead of copying the legacy cache, and promotion still falls back to a byte copy. `shed zig env` reports the view path without taking a checkout lease.
- `shed zig <args>` runs Zig, including `zig init`, with one local cache per checkout under `$SHED_CACHE_DIR`, holding a shared lease for the build. `SHED_DISABLE=1` (or `true`) runs the real Zig without the wrapper.
- `shed setup` links `$SHED_CACHE_DIR/bin/zig` to shed so plain `zig` invocations run through the wrapper.
- A new checkout seeds its cache from a sibling worktree of the same git repository, copying manifests and hardlinking `o/` outputs.
- `shed gc` removes caches whose checkout is gone, idle past 14 days, or over the 20 GiB budget, and prunes unreferenced store blobs. `--max-size` and `SHED_MAX_SIZE` cover worktree caches only; `global/v1` and `store/v1` are excluded.
- `shed dedupe` hardlinks identical `o/` files through `store/v1`.
- `shed status` lists managed caches with size, last use, and whether a cache is in use. It also reports apparent bytes for `global/v1` shared, tools, runs, and `store/v1`, including when no worktree caches exist.
- Automatic collection runs at most once per hour during wrapped builds; `SHED_NO_GC=1` turns it off.
