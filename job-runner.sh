#!/usr/bin/env bash
# Runs one shard of a `herdhost job` on the machine that does the work: a
# worker (inside a kept workspace) or a Latchkey runner (from an uploaded
# bundle). Prints exactly one start line and one exit line; the caller accepts
# no result without them.
#
# usage: job-runner.sh worker|latchkey <directory with job.settings and command.sh> <shard>
set -euo pipefail

readonly mode="$1" shard="$3"
job_dir="$(cd "$2" && pwd)"
readonly job_dir
# shellcheck source=/dev/null # written by job.sh
. "$job_dir/job.settings"

readonly EXIT_SETUP=70
readonly CONTAINER_OWNER=herdhost.job
readonly KILL_GRACE=30s
readonly CPUS_PER_SLOT=8
readonly EXCLUSIVE_WAIT_SECONDS="${HERDHOST_EXCLUSIVE_WAIT_SECONDS:-900}"
readonly START_FREE_GIB="${HERDHOST_START_FREE_GIB:-40}"
readonly LOW_DISK_GIB="${HERDHOST_LOW_DISK_GIB:-20}"
readonly DISK_CHECK_SECONDS="${HERDHOST_DISK_CHECK_SECONDS:-10}"
readonly FULL_DISK_GIB="${HERDHOST_FULL_DISK_GIB:-2}"
# Workers' test runtime leaves its storage in /tmp when a test run is stopped.
readonly LEFTOVERS='miniflare-*'
readonly LEFTOVER_MINUTES="${HERDHOST_LEFTOVER_MINUTES:-360}"
readonly TEMP_DIR="${HERDHOST_TEMP_DIR:-/tmp}"
readonly SHUTDOWN_SCHEDULE="${HERDHOST_SHUTDOWN_SCHEDULE:-/run/systemd/shutdown/scheduled}"
readonly MAX_RESULT_BYTES=$((8 * 1024 * 1024))
readonly shard_dir="$job_dir/shard-$shard"
readonly results_dir="$shard_dir/results"
mkdir -p "$results_dir"

finished=no
finish() {
  local code="$1"
  finished=yes
  printf '\nherdhost-job %s shard %s exit %s\n' "$JOB_ID" "$shard" "$code"
  exit "$code"
}

# Containers run outside the job's session, so ending the job does not end them.
# Podman reads this file for every container the job starts: an init process
# passes signals on, and the annotation says whose container it is.
mark_containers() {
  printf '[containers]\ninit = true\nannotations = ["%s=%s/%s"]\n' \
    "$CONTAINER_OWNER" "$JOB_ID" "$shard" >"$shard_dir/containers.conf"
  export CONTAINERS_CONF_OVERRIDE="$shard_dir/containers.conf"
}

remove_containers() {
  local container owner
  [ -n "${CONTAINERS_CONF_OVERRIDE:-}" ] && command -v podman >/dev/null || return 0
  for container in $(podman ps --quiet --no-trunc); do
    owner="$(podman inspect --format "{{index .Config.Annotations \"$CONTAINER_OWNER\"}}" "$container" 2>/dev/null)" || continue
    [ "$owner" = "$JOB_ID/$shard" ] || continue
    if podman rm --force --time 0 "$container" >/dev/null; then
      echo "removed container ${container:0:12}, which the job left running"
    fi
  done
}

# shellcheck disable=SC2329 # the trap calls it
on_exit() {
  remove_containers 6>&- 7>&- 8>&- 9>&- || true
  [ "$finished" = yes ] || printf '\nherdhost-job %s shard %s setup-failed\n' "$JOB_ID" "$shard"
}
trap on_exit EXIT
fail_setup() {
  printf 'herdhost: %s\n' "$1" >&2
  exit "$EXIT_SETUP"
}

# Workers have one Rust, without rustup, so nothing else would notice that a
# repository pins a different one.
check_rust_version() {
  local wanted actual
  [ -f rust-toolchain.toml ] && command -v rustc >/dev/null || return 0
  wanted="$(sed -n 's/^channel *= *"\([0-9][0-9.]*\)".*/\1/p' rust-toolchain.toml)"
  [ -n "$wanted" ] || return 0
  actual="$(rustc --version | cut -d' ' -f2)"
  case "$actual." in
    "$wanted".*) ;;
    *) fail_setup "the repository pins Rust $wanted, but this machine has $actual" ;;
  esac
}

machine_facts() {
  printf 'machine: %s, %s CPUs, %s MiB memory, load %s\n' "$(uname -srm)" "$(nproc)" \
    "$(awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo)" "$(cut -d' ' -f1-3 /proc/loadavg)"
}

# A kept machine powers off at a set time, whatever runs on it then.
announce_shutdown() {
  local stops_at minutes_left
  stops_at="$(sed -n 's/^USEC=\([0-9]*\)[0-9]\{6\}$/\1/p' "$SHUTDOWN_SCHEDULE" 2>/dev/null)" || return 0
  [ -n "$stops_at" ] || return 0
  minutes_left=$(((stops_at - $(date +%s)) / 60))
  printf 'machine stops at %s, in %s minutes\n' "$(date -u -d "@$stops_at" +%Y-%m-%dT%H:%MZ)" "$minutes_left"
  [ "$minutes_left" -ge "$JOB_TIMEOUT_MINUTES" ] ||
    echo "warning: this job may take $JOB_TIMEOUT_MINUTES minutes; without an exit line it has no verdict"
}

slot_count() {
  local slots="${HERDHOST_SLOTS:-$(($(nproc) / CPUS_PER_SLOT))}"
  [ "$slots" -ge 1 ] || slots=1
  echo "$slots"
}

# Waits for one of the machine's slots, so that jobs sharing it do not starve
# each other. The slot is held until this process ends. The door is only passed
# through: an exclusive job closes it.
take_slot() {
  local slots slot
  slots="$(slot_count)"
  while :; do
    exec 6>"$locks_dir/door"
    flock -s 6
    for ((slot = 1; slot <= slots; slot++)); do
      exec 8>"$locks_dir/slot-$slot"
      ! flock -n 8 || { exec 6>&-; return 0; }
    done
    exec 6>&-
    sleep 2
  done
}

# Names the jobs that run now, with the time since they started.
running_jobs() {
  local running
  for running in "$HOME"/herdhost/runs/*/shard-*; do
    [ ! -e "$running/exit" ] && grep -qs '^commit:' "$running/log" && kill -0 "$(cat "$running/pid")" 2>/dev/null || continue
    printf '%s (%s min) ' "$(basename "${running%/*}")" "$((($(date +%s) - $(stat -c %Y "$running/pid")) / 60))"
  done
}

# Closes the door to later jobs, waits until the running ones have ended, and
# holds the door until this process ends. Gives up when they take too long:
# every later job is waiting too.
take_machine() {
  local slots slot deadline
  slots="$(slot_count)"
  exec 6>"$locks_dir/door"
  flock 6
  deadline=$((SECONDS + EXCLUSIVE_WAIT_SECONDS))
  for ((slot = 1; slot <= slots; slot++)); do
    until flock -n "$locks_dir/slot-$slot" true; do
      [ "$SECONDS" -lt "$deadline" ] ||
        fail_setup "the machine was not free within $((EXCLUSIVE_WAIT_SECONDS / 60)) minutes; still running: $(running_jobs)"
      sleep 2
    done
  done
}

free_gib() { df -Pk "$HOME" | awk 'NR == 2 { print int($4 / 1048576) }'; }

# Counts a directory as left over only when nothing in it changed for hours.
remove_leftovers() {
  local directory removed=0
  while read -r directory; do
    [ -z "$(find "$directory" -mmin "-$LEFTOVER_MINUTES" -print -quit)" ] || continue
    ! rm -rf "$directory" || removed=$((removed + 1))
  done < <(find "$TEMP_DIR" -maxdepth 1 -type d -user "$(id -u)" -name "$LEFTOVERS" -mmin "+$LEFTOVER_MINUTES")
  [ "$removed" -eq 0 ] || echo "disk space is short: removed $removed directories that tests left in $TEMP_DIR"
}

# Build output is only a cache. When space is short, the workspaces that were
# idle longest lose theirs; one with a job in it is locked and stays as it is.
make_room() {
  local root="$1" wanted_gib="$2" lock name directory
  [ "$(free_gib)" -ge "$wanted_gib" ] || remove_leftovers
  while read -r lock; do
    [ "$(free_gib)" -lt "$wanted_gib" ] || return 0
    name="${lock##*/workspace-}"
    for directory in "$root"/work/*/*/; do
      directory="${directory%/}"
      [ "$(tr / _ <<<"${directory#"$root/work/"}")" = "$name" ] || continue
      ! flock -n "$lock" git -C "$directory" clean -ffdxq || echo "disk space is short: cleaned ${directory#"$root/work/"}"
    done
  done < <(ls -tr "$locks_dir"/workspace-* 2>/dev/null)
}

# One job can fill the disk after the others have started. Names the largest
# workspaces while they still exist, then makes room.
watch_disk() {
  local root="$1"
  while sleep "$DISK_CHECK_SECONDS"; do
    [ "$(free_gib)" -lt "$LOW_DISK_GIB" ] || continue
    printf 'herdhost: disk space is low during this job, %s GiB free; largest workspaces:\n' "$(free_gib)"
    du -sh "$root"/work/*/* 2>/dev/null | sort -rh | head -n 5
    make_room "$root" "$LOW_DISK_GIB"
    sleep 60
  done
}

# A workspace keeps ignored files such as build output between jobs. --fresh
# removes those too.
prepare_worker_workspace() {
  local root="$HOME/herdhost" clean=-ffdq
  local repo="$root/repos/$JOB_PROJECT.git"
  readonly locks_dir="$root/locks"
  source_dir="$root/work/$JOB_PROJECT/$JOB_WORKSPACE"
  [ "$JOB_SHARDS" -eq 1 ] || source_dir="$source_dir-$shard"
  mkdir -p "$locks_dir" "${source_dir%/*}"

  echo "waiting for workspace ${source_dir#"$root/work/"}"
  exec 9>"$locks_dir/workspace-$(tr / _ <<<"${source_dir#"$root/work/"}")"
  flock 9
  if [ "$JOB_EXCLUSIVE" = yes ]; then
    echo "waiting for the whole machine"
    take_machine
  else
    echo "waiting for a slot"
    take_slot
  fi
  make_room "$root" "$START_FREE_GIB"
  [ "$(free_gib)" -ge "$START_FREE_GIB" ] ||
    fail_setup "only $(free_gib) GiB of disk are free, and a job needs $START_FREE_GIB"

  exec 7>"$locks_dir/repo-$JOB_PROJECT"
  flock 7
  if [ -e "$source_dir/.git" ]; then
    git -C "$source_dir" checkout -q --detach --force "$JOB_COMMIT"
  else
    git -C "$repo" worktree prune
    git -C "$repo" worktree add -q --detach --force "$source_dir" "$JOB_COMMIT"
  fi
  exec 7>&-
  [ "$JOB_FRESH" = no ] || clean=-ffdxq
  git -C "$source_dir" clean "$clean"
}

prepare_latchkey_workspace() {
  source_dir="$job_dir/source"
  git clone -q --branch herdhost "$job_dir/source.bundle" "$source_dir"
  git -C "$source_dir" checkout -q --detach "$JOB_COMMIT"
}

# Latchkey's one-off jobs return only their log, so small result files travel
# in it. job.sh takes them out again and checks the hash.
print_results() {
  local archive="$shard_dir/results.tar.gz" bytes
  [ -n "$(ls -A "$results_dir")" ] || return 0
  tar -czf "$archive" -C "$results_dir" .
  bytes="$(wc -c <"$archive" | tr -d ' ')"
  [ "$bytes" -le "$MAX_RESULT_BYTES" ] ||
    fail_setup "result files are $bytes bytes compressed; at most $MAX_RESULT_BYTES fit in the log"
  printf '\nherdhost-results %s begin %s\n' "$JOB_ID" "$(sha256sum "$archive" | cut -d' ' -f1)"
  base64 -w 76 "$archive"
  printf 'herdhost-results %s end\n' "$JOB_ID"
}

printf 'herdhost-job %s shard %s start\n' "$JOB_ID" "$shard"
source_dir=""
case "$mode" in
  worker) prepare_worker_workspace ;;
  latchkey) prepare_latchkey_workspace ;;
  *) fail_setup "unknown mode: $mode" ;;
esac
cd "$source_dir"
[ "$(git rev-parse HEAD)" = "$JOB_COMMIT" ] || fail_setup "the workspace is not at $JOB_COMMIT"
[ -z "$(git status --porcelain)" ] || fail_setup "the workspace differs from $JOB_COMMIT"
check_rust_version
machine_facts
[ "$mode" != worker ] || announce_shutdown
printf 'commit:  %s\n' "$JOB_COMMIT"

export HERDHOST_JOB="$JOB_ID" HERDHOST_COMMIT="$JOB_COMMIT" HERDHOST_RESULTS="$results_dir"
export HERDHOST_SHARD="$shard" HERDHOST_SHARDS="$JOB_SHARDS"
watcher=""
if [ "$mode" = worker ]; then
  # Cargo starts one linker per CPU by default. In a large workspace that alone
  # fills the memory and the disk queue of a machine that other jobs share.
  build_jobs="$CPUS_PER_SLOT"
  [ "$JOB_EXCLUSIVE" = no ] || build_jobs="$(nproc)"
  export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$build_jobs}"
  # Debug information makes the test programs of a large workspace many times
  # larger. Panic messages keep their file and line without it.
  export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}" CARGO_PROFILE_TEST_DEBUG="${CARGO_PROFILE_TEST_DEBUG:-0}"
  export CARGO_PROFILE_DEV_STRIP="${CARGO_PROFILE_DEV_STRIP:-symbols}" CARGO_PROFILE_TEST_STRIP="${CARGO_PROFILE_TEST_STRIP:-symbols}"
  watch_disk "$HOME/herdhost" 6>&- 7>&- 8>&- 9>&- &
  watcher=$!
fi
mark_containers
code=0
# The job must not inherit the locks: a process it leaves behind would hold them.
timeout --kill-after="$KILL_GRACE" "${JOB_TIMEOUT_MINUTES}m" \
  bash -eo pipefail "$job_dir/command.sh" </dev/null 6>&- 7>&- 8>&- 9>&- || code=$?
[ -z "$watcher" ] || { pkill -P "$watcher" || true; kill "$watcher" 2>/dev/null || true; wait "$watcher" 2>/dev/null || true; }
remove_containers 6>&- 7>&- 8>&- 9>&-
[ "$code" -eq 0 ] || [ "$(free_gib)" -ge "$FULL_DISK_GIB" ] ||
  fail_setup "the job exited $code with a full disk, so its failure says nothing about the code"
[ "$mode" != latchkey ] || print_results
finish "$code"
