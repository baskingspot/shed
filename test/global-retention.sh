#!/usr/bin/env bash
# Run with `just test-global-retention /path/to/origin-main-shed /path/to/zig`.
# The test uses real Zig only inside a private tmpfs and cache root.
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

tmp=$(mktemp -d /dev/shm/shed-retention.XXXXXX)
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
id -u >"$PAUSE_DIR/$PAUSE_NAME.uid"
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
make_project "$tmp/mount-a"
make_project "$tmp/mount-b"

# Reuse one checkout serially across v2, v1, and v2 wrappers.
(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$NEW_SHED" zig build --summary all
) >"$tmp/seed-new-first.log" 2>&1
(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$OLD_SHED" zig build --summary all
) >"$tmp/seed-old.log" 2>&1
(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$NEW_SHED" zig build --summary all
) >"$tmp/seed-new-second.log" 2>&1
[[ -d $v1 && -d $v2/shared/o ]] || fail "serial v1/v2 setup failed"
(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$NEW_SHED" zig env
) >"$tmp/env.log" 2>&1
grep -q 'global/v2/view' "$tmp/env.log" || fail "zig env did not use the v2 view"

# Keep one v1 and one v2 generation live across different checkouts.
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
[[ $(cat "$tmp/pause/new.uid") == $(id -u) ]] || fail "v2 changed the compiler uid"

old_run=
new_run=
for run in "$v1/runs"/*; do
	[[ -d $run ]] || continue
	old_run=$run
done
for run in "$v2/runs"/*; do
	[[ -d $run && -f $run/lease.lock ]] || continue
	new_run=$run
done
[[ -n $old_run && -n $new_run ]] || fail "missing live old or new run"

snapshot "$tmp/busy-v1.before" "$v1"
snapshot "$tmp/busy-v2.before" "$v2/shared" "$v2/tools"
"$NEW_SHED" gc -n --global-max-size=1 >"$tmp/busy-dry.log" 2>&1
snapshot "$tmp/busy-v1.dry" "$v1"
snapshot "$tmp/busy-v2.dry" "$v2/shared" "$v2/tools"
assert_same "$tmp/busy-v1.before" "$tmp/busy-v1.dry"
assert_same "$tmp/busy-v2.before" "$tmp/busy-v2.dry"
"$NEW_SHED" gc --global-max-size=1 >"$tmp/busy-gc.log" 2>&1
snapshot "$tmp/busy-v1.after" "$v1"
snapshot "$tmp/busy-v2.after" "$v2/shared" "$v2/tools"
assert_same "$tmp/busy-v1.before" "$tmp/busy-v1.after"
assert_same "$tmp/busy-v2.before" "$tmp/busy-v2.after"
[[ -d $new_run ]] || fail "live v2 run was collected"
grep -q 'not collected' "$tmp/busy-gc.log" || fail "busy generation was not reported"

# Clean exits remove both run directories.
touch "$tmp/pause/old.release"
wait "$old_pid"
rm -f "$tmp/pause/old.started"
[[ ! -e $old_run ]] || fail "old run survived a clean exit"
touch "$tmp/pause/new.release"
wait "$new_pid"
rm -f "$tmp/pause/new.started"
[[ ! -e $new_run ]] || fail "new run survived a clean exit"

# Leave an unknown run for diagnostics and a recognized run to interrupt.
unknown_run="$v2/runs/unknown"
mkdir -p "$unknown_run/upper"
pending="$v2/.trash/pending"
mkdir -p "$pending"
printf 'pending\n' >"$pending/blob"
printf 'package\n' >"$v2/shared/p/package"
"$NEW_SHED" status >"$tmp/status.log" 2>&1
grep -q ', trash 7 B' "$tmp/status.log" || fail "status did not show pending global trash"
env -C "$tmp/interrupted-project" PAUSE_DIR="$tmp/pause" PAUSE_NAME=interrupted \
	SHED_ZIG="$pause_zig" "$NEW_SHED" zig build --summary all >"$tmp/interrupted.log" 2>&1 &
interrupted_pid=$!
pids+=("$interrupted_pid")
wait_for_file "$tmp/pause/interrupted.started"
interrupted_run=
for run in "$v2/runs"/*; do
	[[ -d $run && -f $run/lease.lock ]] || continue
	interrupted_run=$run
done
[[ -n $interrupted_run ]] || fail "missing recognized run to interrupt"
kill "$interrupted_pid"
kill "$(cat "$tmp/pause/interrupted.started")" 2>/dev/null || true
wait "$interrupted_pid" 2>/dev/null || true
rm -f "$tmp/pause/interrupted.started"
[[ -d $interrupted_run ]] || fail "interrupted run was cleaned synchronously"
touch -d '2 days ago' "$interrupted_run"

# Dry-run reports the aggregate, stale run, and trash without changing anything.
snapshot "$tmp/dry-v1.before" "$v1"
snapshot "$tmp/dry-legacy.before" "$legacy"
snapshot "$tmp/dry-v2.before" "$v2"
"$NEW_SHED" gc -n --global-max-size=1 >"$tmp/final-dry.log" 2>&1
snapshot "$tmp/dry-v2.after" "$v2"
assert_same "$tmp/dry-v2.before" "$tmp/dry-v2.after"
grep -q 'global: would reset outputs and tool layers' "$tmp/final-dry.log" ||
	fail "dry-run did not report the aggregate reset"
grep -q 'stale runs: would remove 1 run' "$tmp/final-dry.log" ||
	fail "dry-run did not report the stale run"
grep -q 'global trash: would remove 1 entry' "$tmp/final-dry.log" ||
	fail "dry-run did not report global trash"

# The quiescent reset ignores the unknown run, recovers trash, and preserves old caches.
"$NEW_SHED" gc --global-max-size=1 >"$tmp/final-gc.log" 2>&1
[[ ! -e $interrupted_run ]] || fail "stale recognized run was not recovered"
[[ -d $unknown_run ]] || fail "unknown run was removed"
[[ ! -e $pending ]] || fail "pending trash was not recovered"
[[ -f $v2/shared/p/package ]] || fail "shared package was removed"
if [[ -n $(find "$v2/shared/o" -mindepth 1 -maxdepth 1 -type d -print -quit) ]]; then
	fail "shared outputs survived the reset"
fi
if [[ -n $(find "$v2/tools" -type f -print -quit) ]]; then
	fail "tool contents survived the reset"
fi
if [[ -n $(find "$v2/.trash" -mindepth 1 -print -quit) ]]; then
	fail "reset trash was not recovered"
fi
snapshot "$tmp/dry-v1.after" "$v1"
snapshot "$tmp/dry-legacy.after" "$legacy"
assert_same "$tmp/dry-v1.before" "$tmp/dry-v1.after"
assert_same "$tmp/dry-legacy.before" "$tmp/dry-legacy.after"
grep -q 'global: reset outputs and tool layers' "$tmp/final-gc.log" ||
	fail "real reset was not reported"

# An existing checkout must rebuild unchanged and after an edit.
(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$NEW_SHED" zig build --summary all
) >"$tmp/existing-unchanged.log" 2>&1
"$tmp/seed-project/zig-out/bin/fixture" >"$tmp/existing-unchanged.out" 2>&1
grep -q fixture-ok "$tmp/existing-unchanged.out" || fail "unchanged checkout did not rebuild"
sed -i 's/fixture-ok/fixture-edited/' "$tmp/seed-project/src/main.zig"
(
	cd "$tmp/seed-project"
	SHED_ZIG="$REAL_ZIG" "$NEW_SHED" zig build --summary all
) >"$tmp/existing-edited.log" 2>&1
"$tmp/seed-project/zig-out/bin/fixture" >"$tmp/existing-edited.out" 2>&1
grep -q fixture-edited "$tmp/existing-edited.out" || fail "edited checkout did not rebuild"

# A new tool id starts cold. The first build misses; the second one hits.
(
	cd "$tmp/after-project"
	SHED_ZIG="$cold_zig" "$NEW_SHED" zig build --summary all
) >"$tmp/after-first.log" 2>&1
if grep -q cached "$tmp/after-first.log"; then
	fail "post-reset build reported a cache hit"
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
assert_same "$tmp/dry-v1.before" "$tmp/final-v1.after"
assert_same "$tmp/dry-legacy.before" "$tmp/final-legacy.after"

# Missing directories must be recreated before either mount. One build publishes first.
mv "$v2/tools" "$v2/tools.interrupted"
mv "$v2/shared/o" "$v2/shared/o.interrupted"
env -C "$tmp/mount-a" PAUSE_DIR="$tmp/pause" PAUSE_NAME=mount-a \
	SHED_ZIG="$pause_zig" "$NEW_SHED" zig build --summary all >"$tmp/mount-a.log" 2>&1 &
mount_a_pid=$!
pids+=("$mount_a_pid")
env -C "$tmp/mount-b" PAUSE_DIR="$tmp/pause" PAUSE_NAME=mount-b \
	SHED_ZIG="$pause_zig" "$NEW_SHED" zig build --summary all >"$tmp/mount-b.log" 2>&1 &
mount_b_pid=$!
pids+=("$mount_b_pid")
wait_for_file "$tmp/pause/mount-a.started"
wait_for_file "$tmp/pause/mount-b.started"
touch "$tmp/pause/mount-a.release"
wait "$mount_a_pid"
rm -f "$tmp/pause/mount-a.started"
touch "$tmp/pause/mount-b.release"
wait "$mount_b_pid"
rm -f "$tmp/pause/mount-b.started"
"$tmp/mount-a/zig-out/bin/fixture" >"$tmp/mount-a.out" 2>&1
"$tmp/mount-b/zig-out/bin/fixture" >"$tmp/mount-b.out" 2>&1
grep -q fixture-ok "$tmp/mount-a.out" || fail "first missing-layout build failed"
grep -q fixture-ok "$tmp/mount-b.out" || fail "second missing-layout build failed"

echo "global retention regression passed"
