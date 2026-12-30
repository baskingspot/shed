# Design notes

Working notes for the choices in shed. Checked against Zig 0.17.1 on
aarch64-linux, 2026-12-20.

## Where the problem came from

On the author's machine `ZIG_LOCAL_CACHE_DIR` pointed at `~/.cache/zig`, the
same directory as the global cache. Three things follow:

- `~/.cache/zig` held 32 GiB across 3,775 `o/` directories, 3,219 `h/`
  manifests, and 3,581 `z/` ZIR files. Nothing in Zig removes any of them.
- Every checkout wrote its local cache into that one directory. Zig names a
  manifest `h/<digest of invocation plus file paths>`, with paths rewritten
  relative to cwd, build root, and cache roots. The same build step in two
  checkouts therefore produces the same manifest file name. A miss takes an
  exclusive flock on that file and holds it for the compile (`std/Build/Cache.zig`
  `Manifest.check`). Holding an flock on a project's manifest by hand stalls
  `zig build` until it is released.
- The manifest file does not record which output digest it belongs to; the
  output digest is computed from the SipHash of the file digests stored inside
  the manifest. Two checkouts with different source contents therefore
  overwrite the same manifest in turn. Alternating A/B builds of the same step
  recompiled and rewrote `o/<digest>` on every switch in a two-copy test.

The global cache holds `p/` package tarballs, `b/` generated builtins, and the
build-runner (`maker`) and `compiler_rt` entries. Its shared manifests are the
intended cross-build sharing point. Local caches hold `h/`, `o/`, `z/`, `c/`,
and `tmp/`.

## What shed does about it

- One local cache per checkout under `$SHED_CACHE_DIR/worktrees/v1/<key>/cache`.
  The key is BLAKE3 of the canonical build root. `shed zig` sets
  `ZIG_LOCAL_CACHE_DIR` to it and runs the real `zig`.
- A shared lease (`lease.lock`, flock shared) for the life of one wrapped
  build. Collection takes the lease exclusive without waiting and renames the
  whole entry into `.trash` before deleting it.
- `.coordination` is held shared while acquiring a lease and exclusive while
  renaming a cache away. Without it a collector could rename a directory
  between a builder creating the directory and opening its lease file.
- A sweep lock (`.sweep.lock`) keeps one collector at a time, and `.sweep`
  mtime throttles automatic collection to once per hour.
- Seeding. A cache with no `h/` manifests looks for the most recently used
  sibling record with the same git common directory, takes its lease exclusive
  without waiting, hardlinks its `o/` tree, copies `c/` blobs, and copies `h/`
  manifests last. Manifests must be independent files because their locks are
  per inode; `o/` outputs are immutable because whole-cache compilations write
  a temp directory and rename it over `o/<digest>`. Manifest paths encode
  prefix indices, not absolute paths, so a copied manifest resolves against
  the destination checkout's build root and cache root.
- The copy order matters. A manifest copied before its output exists leaves a
  cache entry that hits and then fails at install with `FileNotFound`. This
  was reproduced by deleting an `o/<digest>` directory by hand and running
  `zig build`; the manifest hit and install failed with
  `failed updating file ... FileNotFound`. Collection therefore removes whole
  checkout caches and never files inside one.
- Deduplication hashes file contents, not names. Two independent builds of the
  same project at different paths produced the same `o/<digest>` name with
  different bytes in `hello` and `hello_zcu.o` because debug information
  embeds the build path. Only files whose size appears at least twice are
  hashed; identical files are hardlinked through `store/v1/<xx>/<blake3>`.
  `shed dedupe` takes each included checkout lease exclusively in nonblocking
  mode and holds it through the final rename. It skips busy caches.
- `z/` ZIR files are never copied or linked. Zig rewrites them in place and
  the header records the source file's inode and mtime, so another checkout
  always misses.

## Real-Zig checks run by hand

With a throwaway git repository and a private global cache:

- First build in the main checkout: 69 s cold, managed cache created under the
  store.
- Two new `git worktree` checkouts built concurrently: 0 s, both reported the
  compile step `cached`; their `o/` files shared inodes with the main
  checkout's cache.
- Editing `src/main.zig` differently in both worktrees and building both
  concurrently: 2 s total, both compiled (`1s` each in parallel), and each
  binary printed its own message.
- Removing one worktree and running `shed gc`: the removed checkout's cache
  was gone, the other remained.
- `shed dedupe` on the built store: found and linked duplicate dependency
  manifests through `store/v1`; `shed gc` then pruned the unreferenced store
  blob.
- `shed setup` created `$SHED_CACHE_DIR/bin/zig` and a build through the shim
  reported the compile step cached.

When the shared global cache was contended by other running builds, a cold
build-runner compile in one process held the global `h/` manifest and blocked
another checkout for minutes. That is the global cache's shared entry, not a
local cache lock; the overlay below keeps that sharing without the lock wait.

## The global cache overlay

Measured on the host on 2026-12-28 (Zig 0.17.1, aarch64-linux, btrfs):

- Every `zig build` compiles/checks the build runner with
  `.local_cache_strat = .global` (`src/main.zig:352-360`, `5083`), so its
  whole-cache manifest lives in `$ZIG_GLOBAL_CACHE_DIR/h` (`src/Compilation.zig:1973`).
  Executables build `compiler_rt` as a `.lib` subcompilation with
  `dirs.withoutLocalCache()` (`src/Compilation.zig:1785-1837`, `7437`;
  `lib/std/zig.zig:1504-1513`), which puts its manifest in the global cache
  too. `Manifest.check` holds an exclusive flock on a miss and a shared flock
  on a hit (`lib/std/Build/Cache.zig:918-938`, `1011-1014`, `1975-2035`).
- Live contention: `/Users/matt/.cache/zig/h/2560c4f6c27523dc37e52c9b45873bb3`
  holds `compiler/Maker.zig` (strings). `zig init` blocked in
  `locks_lock_inode_wait` for 5m35s while another build compiled the maker.
  Two concurrent `zig build test` runs in http and stdx worktrees (separate
  local caches, default shared global cache) each waited 48.09s in
  `flock(... LOCK_SH)` on that manifest, then blocked again in `LOCK_EX` until
  a 90s timeout. The host had four distinct Zig 0.17.1 store paths in use
  (08q2a8, 5hhlg5, np41sq, x1rys) whose lib/std content differs while the
  manifest name is the same paths+flags hash, so variants recompiled the maker
  under the same exclusive lock forever. `~/.cache/zig` was 73 GiB (71 GiB in
  `o/`, 6067 `h/` manifests).
- Controlled cold `compiler_rt` test (two checkouts, separate local caches,
  shared global cache): one build held `LOCK_EX` on `h/ef367bdd...` for 4.68s;
  the second's `LOCK_SH` waited 4.672s. With isolated global caches both
  compiled concurrently and each stored its own 4.0 MiB `o/2d87...`. The
  outputs had different sha256 hashes because the global-cache path is
  embedded in debug info, so content hardlinks would not dedupe them.
- Overlay layout: `global/v2/shared/{o,p}` and `global/v2/tools/<id>/{h,z,b}`
  start empty and never read the legacy global cache. Promotion clones when
  possible and falls back to a plain copy. `tools/<id>` is keyed by BLAKE3 of
  the realpath of the zig executable. This cold rule avoids stale manifests
  after a reset and avoids a full copy of the legacy outputs.
- Each invocation creates `runs/<random>/{upper,work}` and mounts an overlay
  at the fixed `global/v2/view` inside a private user and mount namespace
  using `std.os.linux.unshare`/`mount` syscalls (`CLONE_NEWUSER`, uid/gid
  maps, `CLONE_NEWNS`, `MS_REC|MS_PRIVATE`, mount option `userxattr`). The
  child gets `ZIG_GLOBAL_CACHE_DIR` set to that one fixed path for every
  build, so compiled artifacts embed the same path and outputs deduplicate.
  An explicit `ZIG_GLOBAL_CACHE_DIR` outside `~/.cache/zig` and
  `SHED_GLOBAL_CACHE=off` both leave the global cache alone.
- Every writable `h/` open copies up into the private upper layer, so
  manifest flocks never cross invocations. Promotion after zig exits copies
  new `o/<digest>` and `b/<hash>` directories to a fresh temp directory in the
  shared/tools layer with reflink per file, then atomically renames with
  `renamePreserve`; upper directories are not renamed directly because
  overlayfs sets `user.overlay.opaque` on them. `h/` manifests are copied to
  a temp file and renamed over the target when content differs (identical
  copy-ups and `timestamp` are skipped). Outputs and builtins are promoted
  before manifests. Any output failure stops the manifest pass. Nothing is
  promoted unless zig exits 0: a failed or interrupted build can leave a
  partial output directory or an unfinalized manifest, and a partial
  `o/<digest>` in the shared lower layer would poison later hits. `z/` is
  never promoted. Cleanup chmods the mode-000
  overlay `work/work` directory before deleting the run; `shed gc` removes
  runs older than one day.
- A new run takes `lease.lock` shared before an atomic rename publishes the
  directory. It also holds `.generation.lock` shared through unmount,
  promotion, and run cleanup. Global collection takes the generation lease
  exclusively in nonblocking mode before it scans or resets the generation.
  Collection does not traverse the legacy `global/v1` layout. Missing layout
  directories are recreated empty after an interrupted reset.
- Real concurrency check with the overlay: another process held an exclusive
  flock on the lower shared `h/2560...` and `h/ef36...`. Two concurrent
  `shed zig build test` runs in two checkouts both exited 0 in 13.58s total;
  `strace -f -T -e flock` showed no flock wait above 0.5s in either run, and
  every flock was on the checkout's local cache or `global/v1/view/h/...` (no
  lock on the legacy `~/.cache/zig`). `runs/` and `view/` were empty after
  both exited. A warm rebuild took 2.0s with the compile step cached.
  `docs/slop/design.md` numbers are from runs on 2026-12-28.

## Rebuild timing on 2026-12-30

The host was launchpad (aarch64-linux, NixOS). The old binary used ReleaseSafe
from the Nix hook. The current binary used the default Debug mode. The
comparison therefore does not isolate ZIR cost.

A prewarmed plain Zig control had 728 `z/` files. Old shed had 728. Current
shed had 0. Ten interleaved one-line edits produced these medians:

| Variant | Median |
| --- | ---: |
| Plain Zig | 1692.1 ms |
| Old shed | 1766.7 ms |
| Current shed | 1817.0 ms |

CPython's subprocess wait loop caps sleep at 50 ms. The samples cluster at
that interval. Current was slower than old in 8 of 10 rounds and plain in 10
of 10. The build modes and wait quantization make the comparison inconclusive.
`z/` remains unpromoted.

## Limits kept in view

- `-fincremental` writes files under `o/` in place. Seeing the flag, the
  wrapper copies every hardlinked file in that cache to a fresh inode and
  marks the record `incremental`, which keeps the cache out of seeding and
  deduplication from then on. A build script that sets `compile.incremental`
  directly is not visible in argv.
- Cache layout is Zig 0.17.1's. A future Zig release that adds or renames a
  local cache subtree needs `seed.zig` and `dedupe.zig` rechecked. `h/` is
  deliberately treated as opaque bytes: parsing it would pin the tool to one
  SipHash manifest encoding.
- The global cache overlay needs Linux with unprivileged user namespaces and
  overlayfs `userxattr`. Mount failure or a non-Linux host falls back to the
  shared global cache. The overlay promotes whole `o/<digest>` directories;
  a crash can leave a partial upper layer under `runs/`, which `shed gc`
  removes after a day.
- `shed status` reports apparent bytes for `global/v2` shared/tools/runs and
  `store/v1` even with no worktree caches. `shed gc` budgets worktree caches
  only; global and store bytes are not counted. `SHED_DISABLE=1` bypasses the
  wrapper and runs the real `zig`.
- Whole-cache removal is coarse but safe. Trimming individual entries would
  need the manifest parser that this tool avoids.
