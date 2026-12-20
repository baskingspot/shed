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
local cache lock; shed leaves the global cache shared and does not collect it.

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
- Whole-cache removal is coarse but safe. Trimming individual entries would
  need the manifest parser that this tool avoids.
