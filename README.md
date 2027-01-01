<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="shed" height="48">
  </picture>
</h1>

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

```sh
shed zig build
shed status
shed outdated
shed update --dry-run
shed gc --dry-run
```

## What is in it

- [Local caches](https://baskingspot.dev/shed/#local-caches): `shed zig` sets `ZIG_LOCAL_CACHE_DIR` per checkout, seeds a new worktree from a sibling, and holds a shared lease for the build.
- [Global cache](https://baskingspot.dev/shed/#global-cache): on Linux, a private overlay shares compiled global-cache outputs and packages without shared manifest locks.
- [Collection](https://baskingspot.dev/shed/#collection): `shed gc` removes caches whose checkout is gone, idle past the default 14-day window, or over the default 20 GiB budget, `shed rm` removes checkout caches now, and global layers reset over an opt-in budget.
- [Dedupe](https://baskingspot.dev/shed/#dedupe): `shed dedupe` hardlinks identical `o/` files across caches through `store/v1` and skips busy or incremental caches.
- [Dependencies](https://baskingspot.dev/shed/#dependencies): `shed outdated` compares direct `build.zig.zon` pins with upstream tags, and `shed update` moves tag pins or re-fetches branch pins and rewrites the URL and hash.
- [Status](https://baskingspot.dev/shed/#status): `shed status` reports cache usage, global layer sizes, store size, and each managed checkout, sorted by path, size, or last use.
- [Setup](https://baskingspot.dev/shed/#setup): `shed setup` links the `zig` shim and prints the `PATH` line; `SHED_ZIG` names the real compiler.

Not implemented:

- Partial collection: `shed gc` removes a whole checkout cache or resets a whole global layer, never files inside one.
- A worktree budget that counts `global/v2` or `store/v1`: `--max-size` covers worktree caches, and `--global-max-size` covers shared global outputs and tool layers.
- A global reset while a build runs: `shed gc` reports `not collected: a build is running` and leaves the layers alone.
- The global overlay outside Linux, with `SHED_GLOBAL_CACHE=off`, or with an explicit `ZIG_GLOBAL_CACHE_DIR` outside the default `~/.cache/zig` (or `$XDG_CACHE_HOME/zig`): Zig uses the shared global cache directly.
- Migration or collection of `global/v1`, or reads of `~/.cache/zig` while the overlay is active: `global/v2` starts empty, so a package already in `~/.cache/zig` downloads again.
- Shared ZIR (`z/`) or an incremental cache from a `build.zig` that sets `compile.incremental = true`: shed sees only `-fincremental` and `--incremental` on the command line; run that project with `SHED_DISABLE=1`.
- A managed local cache path from `shed zig env`: it runs without a checkout lease and reports the overlay's global cache path when active.
- Transitive dependency updates: `shed update` edits only the direct pins in the nearest `build.zig.zon`. It does not resolve the whole dependency graph.
- Branch drift in `shed outdated`: branch pins show as floating. `shed update` re-fetches the branch and compares the content hash.
- Version metadata beyond git tags: a commit pin stays frozen, and an opaque tarball URL with no mapping has no upstream to check.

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

## Documentation

- [The guide](https://baskingspot.dev/shed/): install, wrap a build, run collection, dedupe, and status, and check or update dependencies in `build.zig.zon`.
- [The command reference](https://baskingspot.dev/shed/reference/): every command and option, as `shed help` and `shed help <command>` print them.
- [The changelog](https://baskingspot.dev/shed/changelog/): the notes from each release.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides the toolchain and the
site tools. `just` lists the recipes, `just ci` runs what CI runs, `just guide`
serves the guide with live reload, and `just doc` builds the whole site into
`zig-out/site/shed/`. The command reference page is generated by
`zig build reference`. `just test-global-retention OLD_SHED REAL_ZIG` runs the
mixed-version real-Zig regression against a temporary cache, `just package`
builds the Nix package offline, and `just nix-hash` prints the package-set hash
after a dependency bump.

## License

MIT. See `LICENSE`. The logo files in `docs/static/` are baskingspot marks and
are not covered by it. See `docs/static/LICENSE`.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img
src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg"
alt="baskingspot" height="24"></a>
