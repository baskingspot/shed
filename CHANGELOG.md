# Changelog

All notable changes to shed are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `shed zig <args>` runs Zig with one local cache per checkout under `$SHED_CACHE_DIR`, holding a shared lease for the build.
- `shed setup` links `$SHED_CACHE_DIR/bin/zig` to shed so plain `zig` invocations run through the wrapper.
- A new checkout seeds its cache from a sibling worktree of the same git repository, copying manifests and hardlinking `o/` outputs.
- `shed gc` removes caches whose checkout is gone, idle past 14 days, or over the 20 GiB budget, and prunes unreferenced store blobs.
- `shed dedupe` hardlinks identical `o/` files through `store/v1`.
- `shed status` lists managed caches with size, last use, and whether a cache is in use.
- Automatic collection runs at most once per hour during wrapped builds; `SHED_NO_GC=1` turns it off.
