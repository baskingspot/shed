# Changelog

All notable changes to shed are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- `shed outdated` checks upstream repositories concurrently, up to 8 at a time, while keeping dependency rows in manifest order.
- `shed status`, `shed gc`, and automatic sweeps measure checkout caches concurrently while keeping output order.

### Fixed

- `shed status`, `shed gc`, `shed dedupe`, `shed outdated`, and `shed update` no longer wait up to 80 ms for the terminal spinner to stop when work finishes early.

## [0.3.0] - 2027-01-01

### Added

- `shed rm <checkout>...` removes one or more checkout caches now, without waiting for the idle window or the budget. Each cache takes its lease, skips a cache with a live build, and prunes unreferenced store blobs. Shell glob expansion works as with rm.
- `shed status -S` sorts rows by size, largest first, `-t` sorts by last use, newest first, and `-r` reverses the order.

## [0.2.1] - 2027-01-01

### Changed

- `shed update` treats the major version as the compatibility boundary, so `0.x` minor releases update by default and crossing a major version needs `--latest`.

## [0.2.0] - 2027-01-01

### Added

- `shed outdated` lists each direct `build.zig.zon` dependency against upstream release tags. It reports tag, commit, branch, path, and unknown pins, and `--check` exits 1 when a newer release exists or a lookup fails.
- `shed update [dep[@ref]...]` moves tag pins to a compatible release, re-fetches branch pins, leaves commit pins frozen unless named, and updates `.url` and `.hash` in place. `--latest` crosses the compatibility guard, `--dry-run` prints the plan, and `dep@ref` pins an explicit tag, branch, or commit.
- A vanity URL config file at `$SHED_CONFIG` or `$XDG_CONFIG_HOME/shed/config.zon` maps tag archive URLs to git repositories with `{name}`, `{repo}`, and `{version}` templates. `baskingspot.dev` and GitHub tag archives are built in.
- `shed status`, `shed gc`, `shed dedupe`, `shed outdated`, and `shed update` show a one-line spinner on stderr while they measure caches or wait on network lookups. Piped output has no progress line.

### Changed

- Running `shed` with no command prints help and exits 0 instead of reporting a missing command.

## [0.1.1] - 2026-12-30

### Fixed

- `shed status` reports a global layer as `(incomplete)` instead of failing with `AccessDenied` when a directory beneath it cannot be read, such as a stale overlay run's mode-000 `work/work`.

## [0.1.0] - 2026-12-30

### Added

- `shed zig` mounts a private overlay view of Zig's global cache under `$SHED_CACHE_DIR/global/v2` on Linux, so concurrent builds share compiled global-cache outputs without waiting on manifest locks. `SHED_GLOBAL_CACHE=off` disables it. Each new Zig binary starts with empty tool layers, so its first build is cold. shed has its own package cache shared by every Zig; the first build that needs a package downloads it even if `~/.cache/zig` already has it. Promotion falls back to a byte copy when reflink is unsupported. `shed zig env` reports the view path without taking a checkout lease.
- `shed zig <args>` runs Zig, including `zig init`, with one local cache per checkout under `$SHED_CACHE_DIR`, holding a shared lease for the build. `SHED_DISABLE=1` (or `true`) runs the real Zig without the wrapper.
- `shed setup` links `$SHED_CACHE_DIR/bin/zig` to shed so plain `zig` invocations run through the wrapper.
- A new checkout seeds its cache from a sibling worktree of the same git repository, copying manifests and hardlinking `o/` outputs.
- `shed gc` removes caches whose checkout is gone, idle past 14 days, or over the 20 GiB budget, and prunes unreferenced store blobs. `--max-size` and `SHED_MAX_SIZE` cover worktree caches only; `global/v2` and `store/v1` are excluded from that budget. `--global-max-size SIZE` and `SHED_GLOBAL_MAX_SIZE` set an opt-in budget for shared global outputs and tool layers under `global/v2` (default disabled); packages, runs, and the store are excluded. Over that budget and quiescent, collection resets those layers in one aggregate step; a busy build leaves them untouched. Output aligns columns, labels sizes as apparent, and never says bytes were freed. Stale runs, removed trash, and store pruning are reported in dry-run and real runs, and a failed global collection exits 1.
- `shed dedupe` hardlinks identical `o/` files through `store/v1` and reports caches skipped because a build holds their lease and pruned store blobs.
- `shed status` leads with worktree count and budget use, reports apparent bytes for global shared, tools, runs, pending global trash, and `store/v1`, shows global output and tool-layer use against `SHED_GLOBAL_MAX_SIZE` when set, and lists each cache with size, last use, state, and checkout path last. States include idle and in use. TTY output respects `NO_COLOR` and color environment settings; pipes stay plain.
- Automatic collection runs at most once per hour during wrapped builds and is silent on success, except one stderr line when it resets the global cache and the build starts cold; `SHED_NO_GC=1` turns it off. Invalid configuration values still warn.
- `shed help <command>` and per-command `--help` show command help. Unknown options quote the option and point at the command's help; the unknown-command error no longer dumps full usage.

### Fixed

- Deduplication and stale overlay cleanup skip live caches and runs, while released or interrupted builds leave them eligible for later collection.
