#!/usr/bin/env bash
# Run with `just test-global-retention /path/to/origin-main-shed /path/to/zig`.
# The test uses real Zig only inside a temporary HOME and cache root.
set -euo pipefail
shopt -s nullglob

: "${NEW_SHED:?set NEW_SHED to the retention binary}"
: "${OLD_SHED:?set OLD_SHED to the origin/main binary}"
: "${REAL_ZIG:?set REAL_ZIG to a Zig 0.17.1 binary}"

for binary in "$NEW_SHED" "$OLD_SHED" "$REAL_ZIG"; do
	[[ -x $binary ]] || {
		echo "not executable: $binary" >&2
		exit 1
	}
done
[[ $(uname -s) == Linux ]] || {
	echo "SKIP: the global overlay requires Linux" >&2
	exit 77
}

tmp=$(mktemp -d)
pids=()
cleanup() {
	for started in "$tmp"/pause/*.started; do
		kill "$(cat "$started")" 2>/dev/null || true
	done
	for pid in "${pids[@]}"; do
		kill "$pid" 2>/dev/null || true
	done
	rm -rf "$tmp"
}
trap cleanup EXIT

export HOME="$tmp/home"
export XDG_CACHE_HOME="$tmp/xdg"
export SHED_CACHE_DIR="$tmp/shed"
export SHED_NO_GC=1
export REAL_ZIG
unset ZIG_GLOBAL_CACHE_DIR ZIG_LOCAL_CACHE_DIR SHED_ACTIVE SHED_DISABLE SHED_GLOBAL_CACHE
mkdir -p "$HOME" "$XDG_CACHE_HOME/zig/h" "$SHED_CACHE_DIR" "$tmp/pause"

v1="$SHED_CACHE_DIR/global/v1"
v2="$SHED_CACHE_DIR/global/v2"
legacy="$XDG_CACHE_HOME/zig"
sentinel=0123456789abcdef0123456789abcdef
printf 'legacy fixture\n' >"$legacy/h/$sentinel"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

make_project() {
	local dir=$1
	mkdir -p "$dir/src"
	cat >"$dir/build.zig" <<'ZIG'
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const exe = b.addExecutable(.{
        .name = "fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);
}
ZIG
	cat >"$dir/src/main.zig" <<'ZIG'
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    _ = init;
    std.debug.print("fixture-ok\n", .{});
}
ZIG
	git init -q "$dir"
}

snapshot() {
	local output=$1
	shift
	find "$@" \( -type d -perm 000 -prune \) -o -type f -printf '%p %i %s\n' | sort >"$output"
}

assert_same() {
	local before=$1
	local after=$2
	if ! cmp -s "$before" "$after"; then
		diff -u "$before" "$after" || true
		fail "filesystem snapshot changed"
	fi
}

wait_for_file() {
	local path=$1
	for _ in {1..600}; do
		[[ -f $path ]] && return 0
		sleep 0.05
	done
	fail "timed out waiting for $path"
}

pause_zig="$tmp/pause-zig"
cat >"$pause_zig" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$$" >"$PAUSE_DIR/$PAUSE_NAME.started"
while [[ ! -e $PAUSE_DIR/$PAUSE_NAME.release ]]; do
    sleep 0.05
done
exec "$REAL_ZIG" "$@"
SH
chmod +x "$pause_zig"

cold_zig="$tmp/cold-zig"
cat >"$cold_zig" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
exec "$REAL_ZIG" "$@"
SH
chmod +x "$cold_zig"

make_project "$tmp/seed-project"
make_project "$tmp/old-project"
make_project "$tmp/new-project"
make_project "$tmp/interrupted-project"
make_project "$tmp/after-project"

(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$NEW_SHED" zig build --summary all
) >"$tmp/seed.log" 2>&1
[[ -d $v2/shared/o ]] || fail "the new wrapper did not create global/v2"

# Keep one v1 and one v2 lower layer mounted. The old wrapper knows only v1.
env -C "$tmp/old-project" PAUSE_DIR="$tmp/pause" PAUSE_NAME=old \
	SHED_ZIG="$pause_zig" "$OLD_SHED" zig build --summary all >"$tmp/old.log" 2>&1 &
old_pid=$!
pids+=("$old_pid")
env -C "$tmp/new-project" PAUSE_DIR="$tmp/pause" PAUSE_NAME=new \
	SHED_ZIG="$pause_zig" "$NEW_SHED" zig build --summary all >"$tmp/new.log" 2>&1 &
new_pid=$!
pids+=("$new_pid")
wait_for_file "$tmp/pause/old.started"
wait_for_file "$tmp/pause/new.started"

old_run=
new_run=
for run in "$v1/runs"/*; do
	[[ -d $run ]] || continue
	[[ ! -e $run/tool_id ]] || fail "the old wrapper published v2 metadata"
	old_run=$run
done
for run in "$v2/runs"/*; do
	[[ -d $run ]] || continue
	[[ -f $run/tool_id && -f $run/lease.lock ]] || fail "incomplete v2 run"
	new_run=$run
done
[[ -n $old_run && -n $new_run ]] || fail "missing live old or new run"
pause_tool_id=$(cat "$new_run/tool_id")
active_tool="$v2/tools/$pause_tool_id"
[[ -d $active_tool ]] || fail "missing active v2 tool layer"

snapshot "$tmp/v1.before" "$v1"
snapshot "$tmp/active.before" "$v2/shared" "$active_tool"
"$NEW_SHED" gc -n --global-max-size=1 >"$tmp/active-dry.log" 2>&1
snapshot "$tmp/v1.dry" "$v1"
snapshot "$tmp/active.dry" "$v2/shared" "$active_tool"
assert_same "$tmp/v1.before" "$tmp/v1.dry"
assert_same "$tmp/active.before" "$tmp/active.dry"
"$NEW_SHED" gc --global-max-size=1 >"$tmp/active-gc.log" 2>&1
snapshot "$tmp/v1.active" "$v1"
snapshot "$tmp/active.after" "$v2/shared" "$active_tool"
assert_same "$tmp/v1.before" "$tmp/v1.active"
assert_same "$tmp/active.before" "$tmp/active.after"
[[ -d $new_run ]] || fail "live v2 run was collected"

# Clean exits remove both run directories. Later GC must not change either old cache.
touch "$tmp/pause/old.release"
wait "$old_pid"
[[ ! -e $old_run ]] || fail "old run survived a clean exit"
touch "$tmp/pause/new.release"
wait "$new_pid"
[[ ! -e $new_run ]] || fail "new run survived a clean exit"
"$NEW_SHED" status >"$tmp/status.log" 2>&1
grep -q 'legacy global/v1: present (outside gc)' "$tmp/status.log" ||
	fail "status did not report legacy global/v1"

# An unknown v2 run fails closed, including interrupted trash recovery.
unknown_run="$v2/runs/unknown"
mkdir -p "$unknown_run/upper"
pending="$v2/.trash/pending"
mkdir -p "$pending"
printf 'pending\n' >"$pending/blob"
snapshot "$tmp/blocked-v1.before" "$v1"
snapshot "$tmp/blocked-legacy.before" "$legacy"
snapshot "$tmp/blocked-v2.before" "$v2/shared" "$v2/tools" "$v2/.trash"
"$NEW_SHED" gc --global-max-size=1 >"$tmp/blocked-gc.log" 2>&1
snapshot "$tmp/blocked-v2.after" "$v2/shared" "$v2/tools" "$v2/.trash"
assert_same "$tmp/blocked-v2.before" "$tmp/blocked-v2.after"

# A killed recognized run becomes stale-cleanable. It does not unblock the unknown run.
env -C "$tmp/interrupted-project" PAUSE_DIR="$tmp/pause" PAUSE_NAME=interrupted \
	SHED_ZIG="$pause_zig" "$NEW_SHED" zig build --summary all >"$tmp/interrupted.log" 2>&1 &
interrupted_pid=$!
pids+=("$interrupted_pid")
wait_for_file "$tmp/pause/interrupted.started"
interrupted_run=
for run in "$v2/runs"/*; do
	[[ -d $run && -f $run/tool_id ]] || continue
	interrupted_run=$run
done
[[ -n $interrupted_run ]] || fail "missing recognized run to interrupt"
kill "$interrupted_pid"
kill "$(cat "$tmp/pause/interrupted.started")" 2>/dev/null || true
wait "$interrupted_pid" 2>/dev/null || true
[[ -d $interrupted_run ]] || fail "interrupted run was cleaned synchronously"
touch -d '2 days ago' "$interrupted_run"
"$NEW_SHED" gc --global-max-size=1 >"$tmp/interrupted-gc.log" 2>&1
[[ ! -e $interrupted_run ]] || fail "stale recognized run was not recovered"
[[ -d $unknown_run && -f $pending/blob ]] || fail "unknown run stopped blocking GC"
snapshot "$tmp/blocked-v2.interrupted" "$v2/shared" "$v2/tools" "$v2/.trash"
snapshot "$tmp/blocked-v1.after" "$v1"
snapshot "$tmp/blocked-legacy.after" "$legacy"
assert_same "$tmp/blocked-v2.before" "$tmp/blocked-v2.interrupted"
assert_same "$tmp/blocked-v1.before" "$tmp/blocked-v1.after"
assert_same "$tmp/blocked-legacy.before" "$tmp/blocked-legacy.after"

# Remove only the synthetic blocker. Dry-run still preserves trash and every layer.
rm -rf "$unknown_run"
snapshot "$tmp/final-v1.before" "$v1"
snapshot "$tmp/final-legacy.before" "$legacy"
snapshot "$tmp/final-v2.before" "$v2/shared" "$v2/tools" "$v2/.trash"
"$NEW_SHED" gc -n --global-max-size=1 >"$tmp/final-dry.log" 2>&1
snapshot "$tmp/final-v2.dry" "$v2/shared" "$v2/tools" "$v2/.trash"
assert_same "$tmp/final-v2.before" "$tmp/final-v2.dry"
"$NEW_SHED" gc --global-max-size=1 >"$tmp/final-gc.log" 2>&1
snapshot "$tmp/final-v1.after" "$v1"
snapshot "$tmp/final-legacy.after" "$legacy"
assert_same "$tmp/final-v1.before" "$tmp/final-v1.after"
assert_same "$tmp/final-legacy.before" "$tmp/final-legacy.after"
[[ -f $v2/.no-legacy-seed ]] || fail "missing retention tombstone"
[[ ! -e $pending ]] || fail "pending trash was not recovered"
if [[ -n $(find "$v2/shared/o" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -print -quit) ]]; then
	fail "shared outputs survived final eviction"
fi
if [[ -n $(find "$v2/tools" -type f ! -name '.seeded' -print -quit) ]]; then
	fail "tool contents survived final eviction"
fi
markers=("$v2/tools"/*/.seeded)
[[ ${#markers[@]} -gt 0 ]] || fail "tool seed markers were removed"
for marker in "${markers[@]}"; do
	[[ -f $marker ]] || fail "invalid tool seed marker: $marker"
done

# A new tool id must stay cold. The first build misses; the second one hits.
(
	cd "$tmp/after-project"
	SHED_ZIG="$cold_zig" "$NEW_SHED" zig build --summary all
) >"$tmp/after-first.log" 2>&1
if grep -q cached "$tmp/after-first.log"; then
	fail "post-eviction build reported a cache hit"
fi
if [[ -n $(find "$v2/tools" -type f -name "$sentinel" -print -quit) ]]; then
	fail "a new tool id restored the legacy manifest"
fi
"$tmp/after-project/zig-out/bin/fixture" >"$tmp/fixture.log" 2>&1
grep -q fixture-ok "$tmp/fixture.log" || fail "fresh binary did not run"
(
	cd "$tmp/after-project"
	SHED_ZIG="$cold_zig" "$NEW_SHED" zig build --summary all
) >"$tmp/after-second.log" 2>&1
grep -q cached "$tmp/after-second.log" || fail "rebuild did not report a cache hit"
snapshot "$tmp/final-v1.after" "$v1"
snapshot "$tmp/final-legacy.after" "$legacy"
assert_same "$tmp/final-v1.before" "$tmp/final-v1.after"
assert_same "$tmp/final-legacy.before" "$tmp/final-legacy.after"

echo "global retention regression passed"
