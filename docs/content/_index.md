+++
title = "shed"
+++

Keep Zig's local build caches per checkout and its dependency pins current.

Zig never collects its local cache, and one shared `ZIG_LOCAL_CACHE_DIR` makes
worktrees block each other on the same manifest file. shed gives each checkout
its own local cache under one managed root. It seeds a new worktree from a
sibling of the same repository, hardlinks identical outputs through a content
store, and removes caches whose checkout is gone, whose last build is old, or
whose total passes a budget.

A Zig dependency is a URL and a content hash, with no registry to list its
releases. `shed outdated` checks every direct pin in `build.zig.zon` against
the tags in its upstream repository. `shed update` rewrites a pin to a newer
release or re-fetches a branch and updates its hash. A commit pin stays frozen
unless you name a target.

On Linux, shed also gives each build a private overlay view of Zig's global
cache. Concurrent builds share compiled outputs without waiting on the build
runner's manifest lock. The global budget is opt-in: `--global-max-size` and
`SHED_GLOBAL_MAX_SIZE` reset shared outputs and tool layers in one step when
their apparent size exceeds the budget and no build is using them.

- [Local caches](#local-caches): `shed zig` sets `ZIG_LOCAL_CACHE_DIR` per checkout, seeds a new worktree from a sibling, and holds a shared lease for the build.
- [Global cache](#global-cache): on Linux, a private overlay shares compiled global-cache outputs and packages without shared manifest locks.
- [Collection](#collection): `shed gc` removes caches whose checkout is gone, idle past the default 14-day window, or over the default 20 GiB budget, `shed rm` removes checkout caches now, and global layers reset over an opt-in budget.
- [Dedupe](#dedupe): `shed dedupe` hardlinks identical `o/` files across caches through `store/v1` and skips busy or incremental caches.
- [Dependencies](#dependencies): `shed outdated` compares direct `build.zig.zon` pins with upstream tags, and `shed update` moves tag pins or re-fetches branch pins and rewrites the URL and hash.
- [Status](#status): `shed status` reports cache usage, global layer sizes, store size, and each managed checkout.
- [Setup](#setup): `shed setup` links the `zig` shim and prints the `PATH` line; `SHED_ZIG` names the real compiler.
- [Limits](#limits): what collection does not touch, where the global overlay does not run, and which caches stay private.

The [command reference](reference/) lists every command and option, as
`shed help` and `shed help <command>` print them.

# Getting started

## Install

`shed zig` runs the real `zig`, so `zig` must be on `PATH`, or `SHED_ZIG` must
name its path.

With Homebrew, on macOS or Linux:

```sh
brew install --cask baskingspot/tap/shed
```

With mise:

```sh
mise use -g github:baskingspot/shed
```

With Nix:

```sh
nix run github:baskingspot/shed -- zig build
```

Each [release](https://github.com/baskingspot/shed/releases) has a tarball for
`linux-x64`, `linux-arm64`, and `macos-arm64`, and a `SHA256SUMS` file. The
archives are attested, so check a download with:

```sh
gh attestation verify FILE -R baskingspot/shed --signer-repo baskingspot/gh-actions
```

From source:

```sh
zig build install -Doptimize=ReleaseFast --prefix $HOME/.local
```

## Wrap a build

Run `shed zig` with the Zig arguments after it:

```sh
shed zig build
shed zig build test
shed zig init
```

Arguments go to the real `zig` unchanged, stdio is inherited, and `shed` exits
with Zig's status. The checkout is the directory of `--build-file` when given,
else the nearest directory above the current directory that contains a
`build.zig`, else the current directory. `shed` resolves that path and names
the checkout cache after it.

`shed zig` passes the call to the real `zig` unchanged with no arguments, with
`--help`, `-h`, `--version`, `-v`, or `--cache-dir`, or with a command that
does not touch a build cache: `version`, `targets`, `fmt`, `ast-check`,
`fetch`, `libc`, `help`, or `reduce`. Set `SHED_DISABLE=1` or
`SHED_DISABLE=true` to bypass the wrapper for every invocation.

## Try a real build

Set `SHED_CACHE_DIR` when you want a cache root other than the default,
`$XDG_CACHE_HOME/shed` or `~/.cache/shed`. Use a scratch `SHED_CACHE_DIR` when
you want to try the overlay or a budget without touching a working cache. Run
`shed zig build` in a checkout, then `shed status` to see the root and apparent
sizes, and `shed gc --dry-run` to see what collection would remove before you
run `shed gc`. A first build through the overlay is cold. On a terminal, shed
draws a one-line spinner on stderr while it measures caches or waits for a
network lookup, and clears it before printing results. Piped output has no
progress line.

# Local caches

`shed zig` sets `ZIG_LOCAL_CACHE_DIR` to
`$SHED_CACHE_DIR/worktrees/v1/<checkout digest>/cache`, where the digest is
BLAKE3 of the checkout's canonical build root. Each checkout has its own
manifest directory (`h/`), so two checkouts of one repository do not wait on
each other's manifest locks. The entry also holds `record.json`, which names
the checkout path, repository id, and last use, and `lease.lock`.

## Seed a new checkout

A checkout cache with no manifests copies them, and its configuration blobs
(`c/`), from the most recently used sibling cache of the same git repository.
It hardlinks that sibling's `o/` outputs first and copies `h/` manifests last,
so an interrupted seed cannot leave a manifest naming an output that does not
exist. A busy sibling is skipped. Unchanged build steps hit on the first build.
A sibling is another checkout whose `record.json` carries the same absolute git
common directory.

ZIR files under `z/` are never copied or linked. Zig rewrites them in place
and records the source inode and mtime, so they never transfer between
checkouts.

## Incremental builds

A wrapped build that passes `-fincremental` or `--incremental` copies every
hardlinked file under `o/` to a fresh inode before running, then marks the
cache incremental. Seeding and dedupe skip an incremental cache from then on.
A `build.zig` that sets `compile.incremental = true` is invisible to the
wrapper; run that project with `SHED_DISABLE=1` so shed does not share its
outputs.

# Global cache

Zig compiles the build runner and `compiler_rt` into its global cache and holds
their manifest locks for the compile. On Linux, `shed zig` gives each build a
private overlay view at `$SHED_CACHE_DIR/global/v2/view` and sets
`ZIG_GLOBAL_CACHE_DIR` to that path. The view mounts the shared outputs and
packages under `shared/{o,p}` and the per-binary tool layers under
`tools/<id>/{h,z,b}` as lower layers over a per-build upper layer in
`runs/<random>/{upper,work}`. Every writable `h/` open copies up into the
private upper layer, so manifest locks are per build.

## Shared layers and promotion

`tools/<id>` is keyed by BLAKE3 of the real path of the Zig executable, so two
Zig builds from different store paths have separate tool layers. Shared outputs
are `shared/o`; packages are `shared/p`. New outputs (`o/`) and generated
builtins (`b/`) land in the shared layers when Zig exits 0, then manifests
(`h/`) and new package files (`p/`). No manifest is promoted when an output or
builtin promotion fails. A failed build promotes nothing. A crashed run leaves
its directory under `runs/`, and `shed gc` removes it after a day when no build
holds its lease. Promotion clones each file when the filesystem supports
reflink and falls back to a byte copy otherwise. `z/` is never promoted.

Each new Zig binary starts with empty tool layers, so its first build is cold.
shed has its own package cache in `shared/p`, shared by every Zig. The first
build that needs a package downloads it, even when `~/.cache/zig` already has
it. The view path is fixed, not per run, so paths embedded in compiled
artifacts are identical and outputs deduplicate.

When the overlay is active, `shed zig env` runs through the view without taking
a checkout lease or creating a local cache, so it reports the global cache path
that builds use.

## When the overlay is off

The overlay needs Linux user namespaces and overlayfs with `userxattr`. On
other systems, with `SHED_GLOBAL_CACHE=off`, with an explicit
`ZIG_GLOBAL_CACHE_DIR` outside the default `~/.cache/zig` (or
`$XDG_CACHE_HOME/zig`), or when mounting fails, Zig uses the shared global
cache directly. A mount failure during a build prints a warning first:

```text
shed: global cache overlay unavailable (...); using the shared global cache
```

`shed` never modifies the legacy `~/.cache/zig` cache or its package directory.
A `global/v1` tree from an older local build is left untouched; shed does not
migrate or collect it.

# Collection

`shed gc` scans every managed checkout cache under `worktrees/v1`. It removes a
cache when its checkout directory is gone, when its last build is older than
the idle window, or when the remaining worktree caches exceed the size budget,
oldest first. The defaults are 14 days and 20 GiB. `--idle-days N` and
`SHED_IDLE_DAYS` set the window; `0` disables idle collection. `--max-size SIZE`
and `SHED_MAX_SIZE` set the worktree budget; `0` disables it. Flags set one
`shed gc` run; the environment values also drive `shed status` and automatic
collection.

## What collection does

Collection takes a cache's lease exclusively without waiting. A cache with a
live build is skipped and counted as `skipped N caches in use`. One collector
runs at a time under `worktrees/v1/.sweep.lock`; a second `shed gc` exits 1 with
`shed gc: another collection is already running; try again later`. Collection
renames a whole cache directory into `worktrees/v1/.trash` before deleting it.
It never deletes files inside a cache: a manifest does not record its output
digest, so a partial cache would hit and then fail at install with
`FileNotFound`.

A real run removes pending trash and prunes `store/v1` blobs that no cache
links to. `--dry-run` (`-n`) reports planned removals, stale runs, trash, store
pruning, and global resets without deleting or resetting anything.

## Remove caches now

`shed rm <checkout>...` removes managed checkout caches without waiting for
the idle window or the size budget. Each checkout is the canonical path of its
build root, and the shell expands globs before shed sees them. Each cache takes
its lease exclusively, skips a cache with a live build, renames into trash, and
prunes unreferenced `store/v1` blobs. `--dry-run` (`-n`) reports the sizes
without changing anything. An unknown or busy target reports an error and
leaves the remaining targets to run.

```sh
shed rm /home/you/src/old-worktree
shed rm /home/you/src/{foo,bar}
```

## Set a global budget

The worktree budget does not count `global/v2` or `store/v1`. The global budget
is opt-in: `--global-max-size SIZE` and `SHED_GLOBAL_MAX_SIZE` default to `0`,
which disables it. When set, it covers the apparent size of
`global/v2/shared/o` and `global/v2/tools` only. Packages (`shared/p`), runs,
worktrees, and `store/v1` are excluded.

When those two layers exceed the budget and no build holds the generation
lease, `shed gc` resets them in one step: it renames `tools` and `shared/o`
into `global/v2/.trash` and recreates empty directories. Packages stay. When a
build is running, it leaves the layers untouched and reports
`global: not collected: a build is running` with exit status 0. A failed
global collection exits 1. `--dry-run` reports
`global: would reset outputs and tool layers, <used> of <budget> apparent`
without changing anything. A real run removes global trash after the reset.
The next build after a reset starts cold.

```console
$ SHED_GLOBAL_MAX_SIZE=1G shed gc --dry-run
would remove    812 MiB  /home/you/src/project  (checkout gone)
global: would reset outputs and tool layers, 1.7 GiB of 1 GiB apparent
worktrees: would remove 1 cache, 812 MiB apparent; kept 2 caches, 1.3 GiB apparent of 20 GiB budget
would prune 3 unreferenced store blobs, 24 MiB
```

## Use the budget safely

Start with `shed gc --dry-run` and a budget you choose. A reset runs only when
no build holds the generation lease, so a live build leaves the layers alone.
The reset replaces whole layers and never removes files under a manifest. It
keeps packages, runs, worktrees, `store/v1`, `global/v1`, and `~/.cache/zig`.
Expect a cold build after a reset. Automatic collection and `shed status` read
`SHED_GLOBAL_MAX_SIZE` from the environment; `--global-max-size` applies to
`shed gc` only.

## Automatic collection

A wrapped build runs collection at most once per `SHED_GC_INTERVAL` (default
`1h`) before it starts Zig. `SHED_NO_GC=1` disables automatic collection.
Successful automatic collection prints nothing, except one stderr line when it
resets the global cache and the build starts cold:

```text
shed: reset global cache (74 GiB apparent over 40 GiB budget); this build starts cold
```

Invalid configuration values print a warning and keep the default or the other
valid values. `shed gc` reports the worktree summary, the global result,
`stale runs:`, `trash:`, `global trash:`, and `would prune` or `pruned` store
blobs. Sizes are apparent bytes.

# Dedupe

`shed dedupe` hashes files under `o/` in managed caches that share a size with
another file and hardlinks identical contents through
`store/v1/<xx>/<blake3>`. It compares content, not output directory names: the
same `o/<digest>` in two checkouts can hold different bytes because debug
information records the build path. Manifests (`h/`), configuration blobs
(`c/`), and ZIR (`z/`) are never touched.

Dedupe skips a cache marked incremental. It takes each included checkout's
lease exclusively without waiting; a cache with a live build is skipped and
counted in `skipped N caches in use`. A real run holds each lease through the
final rename, so a build that starts in a checkout dedupe is processing waits
until dedupe releases it. Dedupe holds the sweep lock, so one collection runs
at a time, and it prunes unreferenced `store/v1` blobs when it finishes.

```sh
shed dedupe --dry-run
shed dedupe
```

The dry run reports what would be linked and pruned without changing files.
Output is `no duplicate outputs across N scanned files`, or `would link` or
`linked N files in G groups, X saved`, followed by skipped caches and pruned
blobs when nonzero.

# Dependencies

`shed outdated` and `shed update` operate on the direct dependencies in the
nearest `build.zig.zon` above the current directory. There is no package
registry to query. A pin is resolved through its URL: a `git+` URL names its
own repository, a tag archive URL is mapped to a repository by a rule, and an
opaque tarball URL with no rule has no upstream.

Each dependency has a pin kind:

- `tag`: the URL names a release tag, such as `https://baskingspot.dev/stdx/v0.11.0.tar.gz` or a GitHub tag archive. shed compares it with the upstream tags.
- `commit`: a `git+` URL ends in a 40-character commit hash. The pin is frozen and never moves on its own.
- `branch`: a `git+` URL names a branch or has no fragment, so it follows a moving ref. The manifest hash pins the content that was fetched.
- `path`: a local `.path` dependency. It is reported and skipped.
- `unknown`: a URL that matches no mapping has no upstream. It is reported and skipped.

## Check for updates

`shed outdated` prints one row per direct dependency with its pin kind,
current value, newest release, and status. `current` means no newer release.
`update` means a newer compatible release exists. `newer` means the newest
release crosses the major-version guard. `frozen` marks a commit pin, and
`floating` marks a branch pin. `--check` exits 1 when a newer release exists or
a lookup fails.

```console
$ shed outdated
name      pin  current  latest   status
cli       tag  v0.4.0   v0.4.0   current
stdx      tag  v0.11.0  v0.12.0  update
tool      tag  v1.2.0   v1.3.0   update
local     path -        -        path
mystery   unknown -     -        unknown
```

Tag pins compare against stable `vX.Y.Z` or `X.Y.Z` tags. Prerelease tags are
ignored unless named with `@`. A commit pin has no candidate. A branch pin is
reported as floating; `shed update` re-fetches it to detect a new hash.

## Move pins

`shed update` rewrites `.url` and `.hash` in `build.zig.zon` and leaves comments
and layout intact. It computes each new hash with the real `zig fetch`. It does
not commit, and `--dry-run` prints the plan without writing the manifest.

With no arguments, `shed update` considers every direct dependency:

- A tag pin moves to the newest compatible release. The guard keeps the same major version, so `0.x` minor releases update by default and `1.x` to `2.x` needs `--latest`. If the newest release crosses a major version and a newer release with the same major exists, the update takes the same-major one.
- A commit pin stays put. Name it with a ref to move it.
- A branch pin re-fetches the same URL and updates the hash when the content changed.
- A path or unknown pin is skipped.

Name one or more dependencies to narrow the update. `dep@ref` pins an explicit
release tag, branch, or 40-character commit:

```sh
shed update stdx
shed update stdx --latest
shed update stdx@v0.12.0
shed update tool@main
shed update tool@0123456789abcdef0123456789abcdef01234567
shed update --dry-run
```

## Vanity URL mappings

Zig locks a tarball URL to a content hash, so a vanity URL needs a mapping to
the repository that holds its tags. `baskingspot.dev` and GitHub tag archive
URLs are built in. A `git+` URL already names its repository.

Add other sources to a config file at `$SHED_CONFIG`, else
`$XDG_CONFIG_HOME/shed/config.zon`, else `~/.config/shed/config.zon`:

```zig
.{
    .vanity = .{
        .{
            .url = "https://pkg.example.com/{name}/{version}.tar.gz",
            .git = "https://git.example.com/team/{name}",
        },
    },
}
```

Each `.url` template needs `{version}` and may use `{name}` and `{repo}`.
Each `.git` template expands the captured values to the repository that
`git ls-remote` queries. Config rules run before built-in rules, so a local
rule can override a built-in one. A URL that matches no rule is reported as
`unknown`.

The current check finds releases with `git ls-remote` and the new hash with
`zig fetch`. It does not walk transitive dependencies or verify the whole
dependency graph after an update.

# Status

`shed status` shows the cache root, worktree usage, apparent sizes for the
global layers and the store, and one row per managed checkout. It reads
`SHED_IDLE_DAYS`, `SHED_MAX_SIZE`, and `SHED_GLOBAL_MAX_SIZE` from the
environment; it takes no budget options.

```console
$ shed status
worktrees: 1 cache, 812 MiB used of 20 GiB budget; idle after 14d
global apparent: shared 1.4 GiB, tools 318 MiB, runs 0 B
global: 1.7 GiB of 10 GiB apparent
store apparent: 402 MiB
root: /home/you/.cache/shed

      size  last used  state  checkout
   812 MiB     2d ago  live   /home/you/src/project
```

The first line counts worktree caches and their apparent size against the
worktree budget, and shows the idle window. The `global apparent` line splits
`global/v2` into shared outputs and packages, tool layers, and runs, and adds
pending trash when it exists. The `global` line appears only when
`SHED_GLOBAL_MAX_SIZE` is greater than zero; it compares `shared/o` plus `tools`
with the budget, not packages. The store line is `store/v1`. Sizes are apparent
bytes, and `(incomplete)` marks one that could not be fully measured.

A cache row has state `live`, `idle` (older than the idle window), `in use`
(a build holds its lease), `gone` (the checkout directory is missing), or
`no record` (the cache has no valid `record.json`). Rows sort by checkout path
by default. `-S` sorts by size, largest first, `-t` sorts by last use, newest
first, and `-r` reverses the order. `no managed caches` replaces the table when
none exist. Output to a pipe is plain. A terminal colors states according to
`NO_COLOR`, `CLICOLOR_FORCE`, and `TERM`.

# Setup

`shed setup` creates `$SHED_CACHE_DIR/bin/zig` as a symlink to the shed
executable and prints the `PATH` line that puts it first. A `zig` invocation
whose basename is `zig` runs `shed zig`; shed skips its own executable when it
searches `PATH` for the real compiler, so the real `zig` stays next on `PATH`.
Set `SHED_ZIG` when shed is the only `zig` on `PATH`. `shed setup` leaves shell
startup files alone; add the printed export line yourself.

Baskingspot dev shells that compose `devShells.shed` from `baskingspot/nix` put
their own `zig` shim first on `PATH` and use the selected Zig toolchain behind
it. The shell hook unsets an inherited `ZIG_LOCAL_CACHE_DIR` that points at
`$HOME/.cache/zig` or `$XDG_CACHE_HOME/zig`, leaves `ZIG_LOCAL_PKG_DIR` alone,
and honors `SHED_DISABLE=1`. No `shed setup` is needed there.

`shed zig ...` works without the shim. `SHED_DISABLE=1` or `SHED_DISABLE=true`
runs the real `zig` without the wrapper.

# Limits

- Collection removes whole checkout caches and resets whole global layers.
  `shed gc` does not trim files inside a cache: Zig manifests do not store an
  output digest next to the manifest digest, so a partial cache can hit and
  then fail at install with `FileNotFound`.
- Worktree and global budgets are separate. `--max-size` and `SHED_MAX_SIZE`
  count only checkout caches under `worktrees/v1`; `global/v2` and `store/v1`
  are excluded. `--global-max-size` and `SHED_GLOBAL_MAX_SIZE`
  count only `global/v2/shared/o` and `global/v2/tools`; packages, runs,
  worktrees, and `store/v1` are excluded. The global budget defaults to `0`.
- A global reset runs only when no build holds the generation lease. A busy
  build leaves the layers untouched, and `shed gc` reports
  `not collected: a build is running` and exits 0. A build after a reset starts
  cold; each new Zig binary also starts with empty tool layers.
- The overlay runs only on Linux with user namespaces and overlayfs `userxattr`.
  With `SHED_GLOBAL_CACHE=off`, an explicit `ZIG_GLOBAL_CACHE_DIR` outside the
  default `~/.cache/zig` (or `$XDG_CACHE_HOME/zig`), non-Linux, or a mount
  failure, Zig uses the shared global cache directly. A mount failure logs
  `shed: global cache overlay unavailable`.
- shed never reads, migrates, or collects `global/v1` or the legacy
  `~/.cache/zig` cache. While the overlay is active, `global/v2` starts empty,
  so a package already in `~/.cache/zig` downloads again on first use.
- ZIR under `z/` is never copied, linked, or promoted. `shed` detects
  `-fincremental` or `--incremental` on the command line and keeps that cache
  out of seeding and dedupe. A `build.zig` that sets `compile.incremental = true`
  is invisible; run that project with `SHED_DISABLE=1`.
- `shed zig env` does not create a checkout cache or take a lease. It reports
  the overlay's global cache path when the overlay is active, not a managed
  local cache path.
- shed supports Linux and macOS and ships `linux-x64`, `linux-arm64`, and
  `macos-arm64` releases. The cache layout follows Zig 0.17.1. Reported sizes
  are apparent bytes, so hardlinks and reflinks never promise reclaimed space.
- Dependency checks need `git` on `PATH` for `git ls-remote`, and `shed update`
  needs the real `zig` for `zig fetch`. `shed outdated` does not fetch branch
  pins: it reports them as floating. `shed update` does not walk the transitive
  dependency graph, so a tag move that splits a package fingerprint in that
  graph is still left to Zig to reject.
