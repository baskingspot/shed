# AGENTS.md

Working notes for AI coding agents in baskingspot/shed.

## What this is

Keep Zig's local build caches per checkout, deduplicated, and collected. It is
incubating: unstable, with no promises about its interface.

A wrapper around `zig` that sets `ZIG_LOCAL_CACHE_DIR` to one cache per checkout
under a managed root, leases each cache while a build runs, seeds a new checkout
from a sibling worktree, hardlinks duplicate outputs, and collects caches whose
checkout is gone or idle. `src/Store.zig` holds the layout and lock protocol;
read its module doc before changing a lock or a rename.

## Environment

Zig 0.17.1, the current stable. The flake is the tool contract, from
`baskingspot/nix`: direnv loads the dev shell from `.envrc`, which provides Zig,
`ziglint`, and the base tools. Nothing comes from the system PATH.
The shell is already in it, so run commands directly. For another directory's
dev shell, use `direnv exec <dir> <command>`. The justfile is the command
interface: `just test`, `just lint`, `just package`, `just ci`. Run `just fmt`
before you commit.

`build.zig.zon`'s `minimum_zig_version` is 0.17.1. This repo builds only on
0.17.

## Rules

- Commit messages are one line, `area: summary`, and every commit is signed. Do not rewrite pushed history.
- Gate commands on their exit codes, and claim only what you ran.
- Format with `ziglint fmt` and lint with `ziglint`. `just fmt` and `just lint` run both, plus `baskingspot-lint src`.
- Unit tests use a fake `zig` shell script so `just test` stays fast. Real Zig is checked by hand with a throwaway git repository and worktrees: build once, add a worktree, confirm the second build reports cached steps, then remove the worktree and run `shed gc --dry-run`. The measured results and cache-format facts live in `docs/slop/design.md`.
- `test/global-retention.sh` is the real-Zig mixed v1/v2 regression. Run it with `just test-global-retention OLD_SHED REAL_ZIG`. It uses only a temporary cache.
- Never delete files inside a Zig cache piecemeal. Collection removes the whole checkout cache because Zig's manifests do not store the output digest next to the manifest digest.
- Manifests (`h/`) are copied, never hardlinked. Outputs (`o/`) may be hardlinked. ZIR (`z/`) is neither copied nor linked.
- This repo's GitHub settings come from `baskingspot/.github`, with `just settings`. Do not change them by hand.
- To graduate the project, follow the `baskingspot-new-repo` skill: logos, a real README, and the audit passing.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: a command, flag, default, cache layout, or supported platform. Docs, CI,
and internal refactors do not need one unless they change how someone uses the
program.

Write from the user's side: what changed, and what they must do about it. Name
the command, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, run `release-prep.py VERSION` in the repo, with the script from
`baskingspot/.github`, review the diff, commit it signed, push, then
`gh workflow run release.yml -f version=X.Y.Z`. The prep moves the Unreleased
section into a dated heading, sets `.version` in `build.zig.zon`, and points the
install command at the tag. The workflow changes no files and creates no commit,
and it refuses a version the changelog does not carry. Do not tag by hand.
