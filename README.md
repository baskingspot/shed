# shed

Keep Zig's local build caches per checkout, deduplicated, and collected.

Zig never collects its local cache, and pointing every checkout at one cache directory makes worktrees block each other on the same manifest file. `shed` gives each checkout its own local cache under one managed root. It seeds a new checkout from a sibling of the same git repository, hardlinks identical outputs through a content store, and removes caches whose checkout is gone, whose last build is old, or whose total passes a budget.

```sh
shed zig build
shed status
shed gc
```

This project is incubating. It is unstable, and its interface will change.

## What it does

`shed zig <args>` sets `ZIG_LOCAL_CACHE_DIR` to
`$SHED_CACHE_DIR/worktrees/v1/<checkout digest>/cache` and runs the real `zig`
with stdio inherited. Each checkout has its own manifest directory, so two
checkouts of one repository do not wait on each other's manifest locks.

On Linux, `shed zig` also sets `ZIG_GLOBAL_CACHE_DIR` to a private overlay view
under `$SHED_CACHE_DIR/global/v2/view`. Zig compiles the build runner and
`compiler_rt` into the global cache and holds their manifest locks for the
compile. The view mounts `shared/{o,p}` and `tools/<id>/{h,z,b}` as lower
layers over a per-build upper layer, so manifest locks are per build. New or
changed manifests and new outputs are promoted to the shared layers when Zig
exits 0; a failed or interrupted build discards its private layer. Each new
Zig binary starts with empty tool layers, so its first build is cold. shed
has its own package cache, shared by every Zig; the first build that needs a
package downloads it, even if `~/.cache/zig` already has it. Promotion falls
back to a byte copy when reflink is unsupported.
`shed zig init` runs through the wrapper too because it touches the global
cache. `shed zig env` runs through the view without taking a checkout lease, so
it reports the global cache path that builds use.

A checkout with no manifests yet copies them, and its configuration blobs, from
the most recently used sibling cache of the same git repository, and hardlinks
that sibling's `o/` outputs. Unchanged build steps hit on the first build.
Manifests are copied, never linked, and they are copied after outputs so an
interrupted seed cannot leave a manifest naming an output that does not exist.

`shed gc` removes a checkout cache when its checkout directory is gone, when its
last build is older than 14 days, or when the worktree total passes 20 GiB,
oldest first. A build holds a shared lease on its cache for its lifetime.
Collection takes the lease exclusive without waiting, skips a busy cache, and
holds a sweep lock so only one collector runs at a time. With
`--global-max-size` or `SHED_GLOBAL_MAX_SIZE` set, collection resets shared
global outputs and tool layers in one step when their apparent size exceeds
the budget and no build is using them. The global budget is disabled by
default. Sizes in `gc` output are apparent bytes: reflinks and hardlinks can
share space, so the output never claims a removable byte count as freed space.
`gc` reports stale runs, removed trash, and store pruning in both dry-run and
real runs. Automatic collection during wrapped builds is silent on success,
except one stderr line when it resets the global cache and the build starts
cold.

`shed dedupe` hashes files under `o/` that share a size with another file and
hardlinks identical contents through `store/v1`. A digest directory name does
not prove equal bytes: the same `o/<digest>` in two checkouts can differ because
debug information records the build path. Caches in use during dedupe are
skipped and reported.

`shed setup` links `$SHED_CACHE_DIR/bin/zig` to the shed executable and prints
the `PATH` line. Invoked as `zig`, shed wraps every invocation. Baskingspot dev
shells from `baskingspot/nix` put `$SHED_CACHE_DIR/bin` first on `PATH` when
its `zig` shim exists, so plain `zig` in those shells runs through shed; hosts
without shed are unchanged.

## Build it

```sh
zig build -Doptimize=ReleaseFast
./zig-out/bin/shed help
```

## Commands

```text
shed zig <args...>      Run zig with a managed per-checkout local cache
shed status             Show the cache root, layers, and managed checkouts
shed gc [options]       Remove caches whose checkout is gone, idle, or over budget
shed dedupe [options]   Hardlink identical outputs across caches
shed setup              Link the zig shim and print PATH instructions
shed version            Print the version
shed help [command]     Show this text, or help for one command
```

`gc` accepts `-n`/`--dry-run`, `--idle-days DAYS`, `--max-size SIZE`, and
`--global-max-size SIZE`. `--max-size` and `SHED_MAX_SIZE` limit worktree
caches only. `--global-max-size` and `SHED_GLOBAL_MAX_SIZE` limit shared global
outputs and tool layers, and default to disabled (`0`). `dedupe` accepts
`-n`/`--dry-run`. `shed help <command>` prints the options for one command.

## Environment

- `SHED_CACHE_DIR` sets the managed root. It defaults to `$XDG_CACHE_HOME/shed`, else `~/.cache/shed`.
- `SHED_ZIG` names the real Zig binary when `shed` is the only `zig` on `PATH`.
- `SHED_DISABLE=1` (or `true`) runs the real `zig` without the wrapper.
- `SHED_NO_GC=1` disables automatic collection during builds.
- `SHED_IDLE_DAYS` and `SHED_MAX_SIZE` set the idle window and worktree cache budget, defaulting to 14 and 20GiB.
- `SHED_GLOBAL_MAX_SIZE` sets the global outputs and tool layers budget, defaulting to disabled (`0`).
- `SHED_GC_INTERVAL` sets the minimum time between automatic sweeps, defaulting to 1h. Sizes take binary suffixes: `K`, `M`, `G`, `T`.
- `SHED_GLOBAL_CACHE=off` disables the global cache overlay and uses the shared global cache directly.

## Layout

```text
$SHED_CACHE_DIR/
  worktrees/v1/<checkout digest>/cache/        ZIG_LOCAL_CACHE_DIR for that checkout
  worktrees/v1/<checkout digest>/record.json   checkout path, repo id, last use
  worktrees/v1/<checkout digest>/lease.lock    shared by builds, exclusive for collection
  worktrees/v1/.coordination                    gate between lease acquisition and removal
  worktrees/v1/.trash/                          caches renamed aside before deletion
  global/v2/shared/{o,p}/                       shared global-cache outputs and packages
  global/v2/tools/<id>/h/                       global manifests per zig binary
  global/v2/tools/<id>/b/                       generated builtins per zig binary
  global/v2/tools/<id>/z/                       empty; ZIR is never promoted
  global/v2/runs/<random>/{upper,work}/         overlay layers for one build
  global/v2/runs/<random>/lease.lock            shared while the run is live
  global/v2/.trash/                             reset generation awaiting cleanup
  global/v2/.generation.lock                    shared by runs, exclusive for a reset
  global/v2/view/                               fixed ZIG_GLOBAL_CACHE_DIR mountpoint
  store/v1/<xx>/<blake3>                        hardlink blobs shared across caches
  bin/zig                                       optional shim installed by `shed setup`
```

## Limits

- The worktree budget counts only worktree caches under `SHED_CACHE_DIR`.
  `--max-size` and `SHED_MAX_SIZE` limit those caches only. The optional global
  budget (`--global-max-size` / `SHED_GLOBAL_MAX_SIZE`, disabled by default)
  covers shared outputs and tool layers under `global/v2`; packages, runs, and
  `store/v1` are excluded. When global layers exceed that budget and no build
  holds the generation lease, `shed gc` resets outputs and tool layers in one
  step. A busy build leaves them untouched.
- `shed gc --dry-run` reports planned cache removals, stale runs, trash, store
  pruning, and global resets without deleting or resetting anything. A real
  run removes stale overlay runs older than a day unless a build holds the run
  lease, and prunes unreferenced store blobs.
- `shed status` reports apparent sizes for `global/v2` shared, tools, runs,
  pending trash, and `store/v1`, even with no worktree caches.
- A `global/v1` tree from an older local build is left untouched; shed does
  not migrate or collect it. Shed never modifies the legacy Zig global cache
  or package directory.
- While the overlay is active, `global/v2` starts empty and never reads
  `~/.cache/zig`. Each new Zig binary starts with empty tool layers, so its
  first build is cold; shed's package cache is shared by every Zig, and a
  package it needs is downloaded on first use even if `~/.cache/zig` already
  has it.
- The overlay needs Linux user namespaces and overlayfs with `userxattr`. On
  other systems, with `SHED_GLOBAL_CACHE=off`, with an explicit
  `ZIG_GLOBAL_CACHE_DIR` outside `~/.cache/zig`, or when mounting fails, Zig
  uses the shared global cache directly; a mount failure during a build warns
  first.
- Whole-cache compilations replace `o/<digest>` by rename and never write inside it, so hardlinking those outputs is safe. `-fincremental` writes outputs in place; shed detects the flag, copies this cache's linked outputs apart, and marks the cache non-shareable. A `build.zig` that sets `compile.incremental = true` is invisible to the wrapper; do not share such a cache.
- ZIR files under `z/` are never copied, linked, or promoted. Zig rewrites them in place and records the source inode and mtime, so they never transfer between checkouts or builds.
- Linux and macOS are supported. The flake and release build those two systems.

## Work on it

Direnv loads the dev shell. `just ci` runs the tests and lint. `just package` builds the Nix package offline, and `just nix-hash` prints the package-set hash to update in `nix/package.nix` after a dependency bump.

## License

MIT. See `LICENSE`.
