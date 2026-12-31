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
readonly KILL_GRACE=30s
readonly CPUS_PER_SLOT=8
readonly START_FREE_GIB="${HERDHOST_START_FREE_GIB:-40}"
readonly FULL_DISK_GIB="${HERDHOST_FULL_DISK_GIB:-2}"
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
trap '[ "$finished" = yes ] || printf "\nherdhost-job %s shard %s setup-failed\n" "$JOB_ID" "$shard"' EXIT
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

# Waits for one of the machine's slots, so that jobs sharing it do not starve
# each other. The slot is held until this process ends.
take_slot() {
  local slots slot
  slots="${HERDHOST_SLOTS:-$(($(nproc) / CPUS_PER_SLOT))}"
  [ "$slots" -ge 1 ] || slots=1
  while :; do
    for ((slot = 1; slot <= slots; slot++)); do
      exec 8>"$locks_dir/slot-$slot"
      ! flock -n 8 || return 0
    done
    sleep 2
  done
}

free_gib() { df -Pk "$HOME" | awk 'NR == 2 { print int($4 / 1048576) }'; }

# Build output is only a cache. When space is short, the workspaces that were
# idle longest lose theirs; one with a job in it is locked and stays as it is.
make_room() {
  local root="$1" lock name directory
  while read -r lock; do
    [ "$(free_gib)" -lt "$START_FREE_GIB" ] || return 0
    name="${lock##*/workspace-}"
    for directory in "$root"/work/*/*/; do
      directory="${directory%/}"
      [ "$(tr / _ <<<"${directory#"$root/work/"}")" = "$name" ] || continue
      ! flock -n "$lock" git -C "$directory" clean -ffdxq || echo "disk space is short: cleaned ${directory#"$root/work/"}"
    done
  done < <(ls -tr "$locks_dir"/workspace-* 2>/dev/null)
  [ "$(free_gib)" -ge "$START_FREE_GIB" ] ||
    fail_setup "only $(free_gib) GiB of disk are free, and a job needs $START_FREE_GIB"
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
  echo "waiting for a slot"
  take_slot
  make_room "$root"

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
printf 'commit:  %s\n' "$JOB_COMMIT"

export HERDHOST_JOB="$JOB_ID" HERDHOST_COMMIT="$JOB_COMMIT" HERDHOST_RESULTS="$results_dir"
export HERDHOST_SHARD="$shard" HERDHOST_SHARDS="$JOB_SHARDS"
# Cargo starts one linker per CPU by default. In a large workspace that alone
# fills the memory and the disk queue of a machine that other jobs share.
[ "$mode" != worker ] || export CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-$CPUS_PER_SLOT}"
code=0
# The job must not inherit the locks: a process it leaves behind would hold them.
timeout --kill-after="$KILL_GRACE" "${JOB_TIMEOUT_MINUTES}m" \
  bash -eo pipefail "$job_dir/command.sh" </dev/null 7>&- 8>&- 9>&- || code=$?
[ "$code" -eq 0 ] || [ "$(free_gib)" -ge "$FULL_DISK_GIB" ] ||
  fail_setup "the job exited $code with a full disk, so its failure says nothing about the code"
[ "$mode" != latchkey ] || print_results
finish "$code"
