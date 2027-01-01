#!/usr/bin/env bash
# `herdhost job` end to end in about a minute, with stand-ins for ssh and
# latchkey: every job really runs, on this machine. The runner needs Linux, so
# elsewhere this starts itself in a container.
#
#   tests/job.sh [workers|latchkey|usage]    # default: all, at the same time
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ "$(uname)" != Linux ]; then
  image=herdhost-job-test
  docker build -q -t "$image" - >/dev/null <<'DOCKERFILE'
FROM debian:stable-slim
RUN apt-get update -q && apt-get install -qy git jq openssl procps bsdextrautils >/dev/null
DOCKERFILE
  exec docker run --rm --init -v "$repo_dir:/herdhost:ro" "$image" /herdhost/tests/job.sh "$@"
fi

if [ $# -eq 0 ]; then
  sections=(workers latchkey usage) pids=() status=0 logs="$(mktemp -d)"
  for section in "${sections[@]}"; do
    "$0" "$section" >"$logs/$section" 2>&1 &
    pids+=($!)
  done
  for index in "${!sections[@]}"; do
    wait "${pids[$index]}" || status=1
    printf '%s\n' "${sections[$index]}"
    cat "$logs/${sections[$index]}"
  done
  rm -rf "$logs"
  exit "$status"
fi

work="$(mktemp -d)"
export HOME="$work/laptop" HERDHOST_JOBS_DIR="$work/jobs" FAKE_ROOT="$work/remote"
mkdir -p "$HOME" "$work/bin" "$FAKE_ROOT"
export PATH="$work/bin:$PATH" GIT_CONFIG_GLOBAL="$work/gitconfig"
export HERDHOST_START_FREE_GIB=0 HERDHOST_LOW_DISK_GIB=0 HERDHOST_FULL_DISK_GIB=0
git config --global user.name test
git config --global user.email test@example.com
git config --global init.defaultBranch main
failures=0

# ssh [options] <host> <command>: runs the command in that host's home.
# While $FAKE_ROOT/<host>.cut exists, a log connection breaks after a second.
cat >"$work/bin/ssh" <<'FAKE'
#!/bin/bash
while [ "${1#-}" != "$1" ]; do case "$1" in -o | -i | -p) shift 2 ;; *) shift ;; esac; done
host="$1"; shift
[ ! -e "$FAKE_ROOT/$host.down" ] || exit 255
mkdir -p "$FAKE_ROOT/$host"; cd "$FAKE_ROOT/$host" || exit 255
case "$*" in *"tail -c"*) if [ -e "$FAKE_ROOT/$host.cut" ]; then
  rm "$FAKE_ROOT/$host.cut"; HOME="$PWD" timeout 1 bash -c "$*"; exit 255; fi ;; esac
HOME="$PWD" exec bash -c "$*"
FAKE
# While $FAKE_ROOT/slow-log exists, a followed log arrives late, as on a busy machine.
cat >"$work/bin/tail" <<'FAKE'
#!/bin/bash
case " $* " in *" -f "*) [ ! -e "$FAKE_ROOT/slow-log" ] || sleep 5 ;; esac
exec /usr/bin/tail "$@"
FAKE
# A container is a file that holds its owner, which podman takes from its settings.
cat >"$work/bin/podman" <<'FAKE'
#!/bin/bash
containers="$FAKE_ROOT/containers"; mkdir -p "$containers"
case "$1" in
  run) sed -n 's/^annotations = \["herdhost.job=\(.*\)"\]$/\1/p' "$CONTAINERS_CONF_OVERRIDE" >"$containers/$2" ;;
  ps) ls "$containers" ;;
  inspect) cat "$containers/${!#}" ;;
  rm) rm "$containers/${!#}" ;;
esac
FAKE
# $FAKE_ROOT/latchkey-mode: rerun, cut or damage what comes back.
cat >"$work/bin/latchkey" <<'FAKE'
#!/bin/bash
mode="$(cat "$FAKE_ROOT/latchkey-mode" 2>/dev/null)"
case "$1" in
  run)
    shift
    while [ "${1#--}" != "$1" ]; do
      case "$1" in --quiet | --detach) ;; --context) context="$2"; shift ;; *) shift ;; esac; shift
    done
    id="cli-$RANDOM$RANDOM"; dir="$FAKE_ROOT/$id"; cp -r "$context" "$dir"
    # The real upload holds back names that look like credentials.
    find "$dir" \( -name '*.env' -o -name '.env*' -o -name '*.key' -o -name '*.pem' -o -name .npmrc \) -delete
    ( cd "$dir"; mkdir home; export HOME="$dir/home"; bash -c "$*"; code=$?
      [ $code = 0 ] || echo "[latchkey-bash-wrapper] BEGIN sidecar POST (url=http://localhost/diagnose)"
      if [ "$mode" = rerun ]; then
        echo "[latchkey] self-heal is running this step again, try 1 of 3"; rm -rf source; bash -c "$*"
      elif [ "$mode" = silent-rerun ]; then rm -rf source; bash -c "$*"; fi
      touch done ) >"$dir.log" 2>&1 </dev/null &
    echo "$id" ;;
  logs)
    until [ -e "$FAKE_ROOT/$2/done" ]; do sleep 0.2; done
    case "$mode" in
      cut) head -n 4 "$FAKE_ROOT/$2.log" ;;
      damage) sed 's/^H4sI/AAAA/' "$FAKE_ROOT/$2.log" ;;
      *) cat "$FAKE_ROOT/$2.log" ;;
    esac ;;
  status) echo '{}' ;;
esac
FAKE
chmod +x "$work/bin/"*

project="$work/demo"
git init -q "$project"
cd "$project"
printf 'target/\n' >.gitignore
echo one >file
git add . && git commit -qm one
first="$(git rev-parse HEAD)"
echo two >file && git commit -qam two
herdhost() { "$repo_dir/herdhost" "$@"; }

check() {
  local description="$1" expected="$2" actual=0
  shift 2
  # output_has reads what the check before it printed.
  "$@" >"$work/current" 2>&1 || actual=$?
  [ "$1" = output_has ] || cp "$work/current" "$work/output"
  if [ "$actual" -eq "$expected" ]; then
    printf 'ok    %s\n' "$description"
  else
    printf 'FAIL  %s: exit %s, expected %s\n%s\n' "$description" "$actual" "$expected" "$(sed 's/^/      /' "$work/current" | tail -n 25)"
    failures=$((failures + 1))
  fi
}
latest() { ls -td "$HERDHOST_JOBS_DIR"/*/ | head -n 1; }
record() { jq -e "$1" "$(latest)job.json"; }
output_has() { grep -q "$1" "$work/output"; }
mode() { printf '%s' "$1" >"$FAKE_ROOT/latchkey-mode"; }
locks_are_free() {
  local lock
  for lock in "$FAKE_ROOT"/box/herdhost/locks/*; do flock -n "$lock" true || return 1; done
}

test_workers() {
check "a passing command exits 0" 0 herdhost job run --on box -- 'grep -q two file'
check "the record names commit, machine and verdict" 0 record \
  ".verdict == \"passed\" and .commit == \"$(git rev-parse HEAD)\" and .shards[0].machine == \"box\" and .shards[0].exit_code == 0"
check "a failing command exits 1" 1 herdhost job run --on box -- 'echo the reason; exit 7'
check "its real exit code is recorded" 0 record '.verdict == "failed" and .shards[0].exit_code == 7'
check "a failure in a pipe counts" 1 herdhost job run --on box -- 'false | true'
check "a command that exits 75 is a failure, not a missing verdict" 1 herdhost job run --on box -- 'exit 75'
check "--commit runs that commit" 0 herdhost job run --on box --commit "$first" -- 'grep -q one file && git log -1 --format=%s | grep -qx one'
echo dirty >file
check "uncommitted work is not sent" 0 herdhost job run --on box -- 'grep -q two file'
git checkout -q file
check "build output is kept between jobs" 0 herdhost job run --on box -- 'mkdir -p target && touch target/kept'
check "... and visible to the next job" 0 herdhost job run --on box -- 'test -e target/kept'
check "leftover untracked files are not" 0 herdhost job run --on box -- 'touch stray; echo changed >file'
check "... and tracked files are restored" 0 herdhost job run --on box -- 'test ! -e stray && grep -q two file'
check "--fresh removes build output" 0 herdhost job run --on box --fresh -- 'test ! -e target/kept'
herdhost job run --on box --workspace idle -- 'mkdir -p target && touch target/kept' >/dev/null 2>&1
export HERDHOST_TEMP_DIR="$work/tmp"
mkdir -p "$HERDHOST_TEMP_DIR"/{miniflare-old,miniflare-new,miniflare-written,other-old}/r2
touch "$HERDHOST_TEMP_DIR/miniflare-written/r2/blob"
find "$HERDHOST_TEMP_DIR"/{miniflare-old,other-old} -exec touch -d '7 hours ago' {} +
touch -d '7 hours ago' "$HERDHOST_TEMP_DIR"/miniflare-written{/r2,}
check "a job with enough disk space" 0 herdhost job run --on box -- true
check "... leaves old test directories alone" 0 test -d "$HERDHOST_TEMP_DIR/miniflare-old"
HERDHOST_START_FREE_GIB=999999 check "a job without enough disk space is no verdict" 75 herdhost job run --on box -- true
check "... after idle workspaces lost their build output" 0 herdhost job run --on box --workspace idle -- 'test ! -e target/kept && grep -q two file'
check "... and old test directories were removed" 1 test -e "$HERDHOST_TEMP_DIR/miniflare-old"
check "... but none that is new, written to, or of another kind" 0 test -d "$HERDHOST_TEMP_DIR/miniflare-new" -a -d "$HERDHOST_TEMP_DIR/miniflare-written" -a -d "$HERDHOST_TEMP_DIR/other-old"
herdhost job run --on box --workspace idle -- 'mkdir -p target && touch target/kept' >/dev/null 2>&1
HERDHOST_LOW_DISK_GIB=999999 HERDHOST_DISK_CHECK_SECONDS=1 check "a job that runs low on disk space still finishes" 0 herdhost job run --on box -- 'mkdir -p target && touch target/own; sleep 4; test -e target/own'
check "... names the largest workspaces" 0 grep -q "largest workspaces" "$(latest)shard-1/log"
check "... and cleans only the idle ones" 0 herdhost job run --on box --workspace idle -- 'test ! -e target/kept'
HERDHOST_FULL_DISK_GIB=999999 check "a failure on a full disk is no verdict" 75 herdhost job run --on box -- 'exit 1'
HERDHOST_FULL_DISK_GIB=999999 check "... but a pass counts" 0 herdhost job run --on box -- true
export HERDHOST_SHUTDOWN_SCHEDULE="$work/shutdown"
check "a job on a machine without a set end" 0 herdhost job run --on box -- true
check "... announces none" 1 grep -q "machine stops" "$(latest)shard-1/log"
printf 'USEC=%s000000\nWARN_WALL=1\nMODE=poweroff\n' "$(($(date +%s) + 1830))" >"$HERDHOST_SHUTDOWN_SCHEDULE"
check "a job that fits before the machine stops" 0 herdhost job run --on box --timeout 20 -- true
check "... is told when that is" 0 grep -q "machine stops at .*, in 30 minutes" "$(latest)shard-1/log"
check "... without a warning" 1 grep -q "warning: this job may take" "$(latest)shard-1/log"
check "a job that may not fit still runs" 0 herdhost job run --on box --timeout 40 -- true
check "... with a warning" 0 grep -q "warning: this job may take 40 minutes" "$(latest)shard-1/log"
check "result files come back" 0 herdhost job run --on box -- 'echo 42 >"$HERDHOST_RESULTS/answer"'
check "... with their content" 0 grep -qx 42 "$(latest)shard-1/results/answer"
check "a worker's job builds with its share of the CPUs" 0 herdhost job run --on box -- 'test "$CARGO_BUILD_JOBS" = 8 && test "$CARGO_PROFILE_TEST_DEBUG" = 0'
export HERDHOST_SLOTS=3
check "a job is running" 0 herdhost job run --on box --workspace early --detach -- 'sleep 6; date +%s%N >"$HERDHOST_RESULTS/end"'
early="$(grep -E '^job-' "$work/output")"
until grep -q '^commit:' "$HERDHOST_JOBS_DIR/$early/shard-1/log" "$FAKE_ROOT/box/herdhost/runs/$early/shard-1/log" 2>/dev/null; do sleep 0.2; done
check "... an exclusive job is queued" 0 herdhost job run --on box --workspace alone --exclusive --detach -- 'date +%s%N >"$HERDHOST_RESULTS/start"; sleep 4; date +%s%N >"$HERDHOST_RESULTS/end"'
alone="$(grep -E '^job-' "$work/output")"
until grep -q '^waiting for the whole machine' "$FAKE_ROOT/box/herdhost/runs/$alone/shard-1/log" 2>/dev/null; do sleep 0.2; done
sleep 1
check "... and a later job passes" 0 herdhost job run --on box --workspace late -- 'date +%s%N >"$HERDHOST_RESULTS/start"'
late="$(basename "$(latest)")"
herdhost job wait "$early" >/dev/null 2>&1; herdhost job wait "$alone" >/dev/null 2>&1
at() { cat "$HERDHOST_JOBS_DIR/$1/shard-1/results/$2"; }
check "the exclusive job started after the running one ended" 0 test "$(at "$alone" start)" -gt "$(at "$early" end)"
check "... and the later one after the exclusive one" 0 test "$(at "$late" start)" -gt "$(at "$alone" end)"
check "a long job is running" 0 herdhost job run --on box --workspace early --detach -- 'sleep 20'
early="$(grep -E '^job-' "$work/output")"
until grep -q '^commit:' "$FAKE_ROOT/box/herdhost/runs/$early/shard-1/log" 2>/dev/null; do sleep 0.2; done
HERDHOST_EXCLUSIVE_WAIT_SECONDS=3 check "an exclusive job that waits too long is no verdict" 75 herdhost job run --on box --workspace alone --exclusive -- true
check "... names the job it waited for" 0 grep -q "still running: $early (" "$(latest)shard-1/log"
check "... and lets later jobs in at once" 0 herdhost job run --on box --workspace late -- true
check "... while the long one still runs" 0 test ! -e "$FAKE_ROOT/box/herdhost/runs/$early/shard-1/exit"
herdhost job cancel "$early" >/dev/null 2>&1 || true
unset HERDHOST_SLOTS
check "--exclusive is refused on Latchkey" 64 herdhost job run --on latchkey --exclusive -- true
check "every shard runs once with its own number" 0 herdhost job run --on box --shards 3 -- 'echo "$HERDHOST_SHARD/$HERDHOST_SHARDS" >"$HERDHOST_RESULTS/n"'
check "... and is recorded" 0 bash -c "cat '$(latest)'shard-*/results/n | sort | paste -sd, | grep -qx 1/3,2/3,3/3"
check "one failed shard fails the job" 1 herdhost job run --on box --shards 3 -- '[ "$HERDHOST_SHARD" != 2 ]'
echo 'sleep 4' >"$FAKE_ROOT/box/.bash_profile"
check "a job on a machine that is slow to start it is not given up" 0 herdhost job run --on box -- 'sleep 3'
rm "$FAKE_ROOT/box/.bash_profile"
touch "$FAKE_ROOT/slow-log"
check "a log that arrives late is still complete" 0 herdhost job run --on box -- 'echo the end'
check "... to its last line" 0 grep -q "^the end" "$(latest)shard-1/log"
rm "$FAKE_ROOT/slow-log"
touch "$FAKE_ROOT/box.cut"
check "a lost connection does not lose or rerun the job" 0 herdhost job run --on box -- 'for i in 1 2 3 4; do echo "line $i"; sleep 1; done'
check "... and the log is whole" 0 bash -c "grep -c '^line' '$(latest)shard-1/log' | grep -qx 4"
check "--detach returns the job's name" 0 herdhost job run --on box --detach -- 'sleep 2; exit 3'
detached="$(grep -E '^job-' "$work/output")"
check "... and wait gives its verdict" 1 herdhost job wait "$detached"
check "... and gives it again when asked again" 1 herdhost job wait "$detached"
check "another job is detached" 0 herdhost job run --on box --detach -- 'for i in 1 2 3; do echo "line $i"; sleep 1; done'
detached="$(grep -E '^job-' "$work/output")"
herdhost job wait "$detached" >/dev/null 2>&1 &
first_wait=$!
check "two waits for one job both give its verdict" 0 herdhost job wait "$detached"
check "... the first one too" 0 wait "$first_wait"
check "... and the log is not written twice" 0 bash -c "grep -c '^line' '$(latest)shard-1/log' | grep -qx 3"
check "a job to cancel starts" 0 herdhost job run --on box --detach -- 'sleep 300'
detached="$(grep -E '^job-' "$work/output")"
sleep 2
check "cancel stops it" 0 herdhost job cancel "$detached"
check "... which is no verdict" 75 herdhost job wait "$detached"
check "... and nothing of it still runs" 1 pgrep -f 'sleep 300'
# A login shell resets PATH, so the stand-in has to be added to it again.
echo "PATH=\"$work/bin:\$PATH\"" >"$FAKE_ROOT/box/.bash_profile"
podman ps >/dev/null && echo job-of-somebody-else/1 >"$FAKE_ROOT/containers/other"
check "a job that leaves a container behind passes" 0 herdhost job run --on box -- 'podman run left'
check "... and the container is removed" 1 test -e "$FAKE_ROOT/containers/left"
herdhost job run --on box --detach -- 'podman run cancelled; sleep 300' >"$work/output" 2>&1
detached_container="$(grep -E '^job-' "$work/output")"
sleep 2
check "a job with a container is cancelled" 0 herdhost job cancel "$detached_container"
sleep 1
check "... and its container is removed" 1 test -e "$FAKE_ROOT/containers/cancelled"
check "... but no container of another job" 0 test -e "$FAKE_ROOT/containers/other"
interrupted="$(cp -R "$HERDHOST_JOBS_DIR/$detached" "$HERDHOST_JOBS_DIR/job-interrupted" && echo job-interrupted)"
rm -rf "$HERDHOST_JOBS_DIR/$interrupted"/{job.json,follower,shard-1/*}
sed -i.bak "s/^JOB_ID=.*/JOB_ID=$interrupted/" "$HERDHOST_JOBS_DIR/$interrupted/job.settings"
check "waiting for a job that never reached a machine is no verdict" 75 herdhost job wait "$interrupted"
check "... and leaves it open" 1 test -e "$HERDHOST_JOBS_DIR/$interrupted/job.json"
check "cancel closes it" 0 herdhost job cancel "$interrupted"
check "... so that list no longer calls it unfinished" 0 bash -c "'$repo_dir/herdhost' job list | grep '$interrupted' | grep -q no-verdict"
check "no lock is held after the jobs" 0 locks_are_free
# The fake compiler is a function there, because the real one comes first in PATH.
echo 'rustc() { echo "rustc 1.100.1 (test)"; }; export -f rustc' >"$FAKE_ROOT/box/.bash_profile"
printf '[toolchain]\nchannel = "1.100.1"\n' >rust-toolchain.toml && git add . && git commit -qm pin
check "the pinned Rust version is accepted" 0 herdhost job run --on box -- true
printf '[toolchain]\nchannel = "1.99.0"\n' >rust-toolchain.toml && git commit -qam pin
check "another Rust version is no verdict" 75 herdhost job run --on box -- true
touch "$FAKE_ROOT/gone.down"
check "an unreachable worker is no verdict" 75 herdhost job run --on gone -- true
mkdir -p "$FAKE_ROOT/box/herdhost/repos"
check "list shows the jobs" 0 bash -c "'$repo_dir/herdhost' job list | grep -q failed"
}

test_latchkey() {
check "a repository must opt in" 1 herdhost job run --on latchkey -- true
git config herdhost.latchkey true
check "a passing command exits 0, with git history" 0 herdhost job run --on latchkey -- 'grep -q two file && [ "$(git rev-list --count HEAD)" = 2 ]'
check "a failing command exits 1" 1 herdhost job run --on latchkey -- 'exit 9'
check "its real exit code is recorded" 0 record '.shards[0].exit_code == 9'
check "... and Latchkey does not see a failure" 1 grep -q 'sidecar POST' "$(latest)shard-1/log"
HERDHOST_FULL_DISK_GIB=999999 check "a failure on a full disk is no verdict" 75 herdhost job run --on latchkey -- 'exit 1'
check "... and Latchkey does not see that either" 1 grep -q 'sidecar POST' "$(latest)shard-1/log"
check "result files travel in the log" 0 herdhost job run --on latchkey --shards 2 -- 'head -c 200000 /dev/urandom >"$HERDHOST_RESULTS/data"; sha256sum <"$HERDHOST_RESULTS/data"'
check "... unchanged" 0 bash -c "cd '$(latest)shard-2' && grep -qF \"\$(sha256sum <results/data)\" log"
check "... and are taken out of it" 1 grep -q '^herdhost-results' "$(latest)shard-2/log"
mode damage
check "damaged result files are no verdict" 75 herdhost job run --on latchkey -- 'echo 1 >"$HERDHOST_RESULTS/x"'
mode cut
check "a log without its end is no verdict" 75 herdhost job run --on latchkey -- true
mode rerun
check "a self-heal rerun is no verdict, even when it passes" 75 herdhost job run --on latchkey -- 'test -e ../again || { touch ../again; false; }'
check "... and says why" 0 output_has 'self-heal'
mode silent-rerun
check "a rerun without a message is no verdict either" 75 herdhost job run --on latchkey -- 'test -e ../again || { touch ../again; false; }'
mode ""
echo 'auto-install-peers=false' >.npmrc && git add .npmrc && git commit -qm npmrc
check "a file that looks like a credential stops the upload" 1 herdhost job run --on latchkey -- true
check "... and is named" 0 output_has '^\.npmrc$'
git config --add herdhost.allowFile .npmrc
check "a file the owner allowed is sent" 0 herdhost job run --on latchkey -- 'test -e .npmrc'
}

test_usage() {
check "a missing target is a usage error" 64 herdhost job run -- true
check "a missing command is a usage error" 64 herdhost job run --on box
check "an unknown commit is a usage error" 64 herdhost job run --on box --commit nope -- true
}

"test_$1"
rm -rf "$work"
echo
[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all checks passed"
