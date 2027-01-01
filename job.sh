# shellcheck shell=bash disable=SC2154 # repo_dir comes from ./herdhost
# `herdhost job`: run a command on one commit, on workers or on Latchkey.
# Sourced by ./herdhost. Every target gives the same record and the same exit code.

readonly jobs_dir="${HERDHOST_JOBS_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/herdhost/jobs}"
readonly LATCHKEY=latchkey
readonly EXIT_JOB_FAILED=1
readonly EXIT_NO_VERDICT=75
readonly MAX_SHARDS=40
readonly DEFAULT_TIMEOUT_MINUTES=60
readonly LATCHKEY_MAX_MINUTES=180
readonly LATCHKEY_SETUP_MINUTES=5
readonly RECONNECT_SECONDS=600
readonly START_SECONDS=60
readonly REMOTE_KEEP_DAYS=7
readonly FAILURE_LINES=40
readonly REMOTE_JOB_GONE=4
# File names Latchkey's own upload would hold back. A bundle would carry them.
readonly CREDENTIAL_NAMES='(^|/)(\.env(\..*)?|[^/]*\.env|\.envrc|\.dev\.vars|[^/]*\.(pem|key|p12|pfx|p8|ppk|jks|keystore|tfstate|tfvars)|id_(rsa|dsa|ecdsa|ed25519)|kubeconfig|\.npmrc|\.netrc|\.pypirc|\.pgpass|\.git-credentials|\.vault-token|\.terraformrc|\.htpasswd|service-?[aA]ccount[^/]*\.json|gcp-credentials[^/]*\.json)$'

job_usage() {
  cat <<'USAGE'
usage: herdhost job run --on <target> [options] -- <command>
       herdhost job wait <job>
       herdhost job cancel <job>
       herdhost job list

  run     run <command> on one commit of the current repository
            --on         latchkey, a pool, or any host with `ssh <name>`
            --commit     what to run (default HEAD). Uncommitted work is never sent
            --name       label for the job (default: job)
            --shards     run this many copies at once; each reads
                         $HERDHOST_SHARD (from 1) and $HERDHOST_SHARDS
            --timeout    minutes allowed per shard (default 60)
            --workspace  workers: which kept build directory to use
                         (default: the name of this checkout's directory)
            --fresh      workers: remove kept build output first
            --exclusive  workers: for timings. Wait until every other job on the
                         machine has ended; later jobs wait for this one.
                         Gives up after 15 minutes (exit 75)
            --size       latchkey: small, medium, large (default) or xlarge
            --budget     latchkey: stop a shard once it has cost this many dollars
            --detach     start the job, print its name and return
  wait    follow a job to its end; use it after --detach or a lost terminal
  cancel  stop a job
  list    show recorded jobs

The command runs in bash with -e and pipefail, at the top of the repository.
Files it writes to $HERDHOST_RESULTS come back with the log. On a terminal the
log of a single shard is shown live; otherwise only the end of a failed one is.

Exit codes: 0 every shard passed; 1 a shard failed; 75 no verdict (the machine,
the network or the service failed); 64 wrong usage. A failed job is never rerun.
USAGE
}

quiet_ssh() { ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$@"; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

load_job() {
  local id="$1"
  [[ "$id" =~ ^[a-z0-9][a-z0-9-]*$ ]] && [ -f "$jobs_dir/$id/job.settings" ] || die "no recorded job '$id'" "$EXIT_USAGE"
  job_dir="$jobs_dir/$id"
  # shellcheck source=/dev/null # written by write_job
  . "$job_dir/job.settings"
}

write_job() {
  local variable
  for variable in JOB_ID JOB_NAME JOB_PROJECT JOB_COMMIT JOB_TARGET JOB_SHARDS JOB_WORKSPACE JOB_FRESH JOB_EXCLUSIVE \
    JOB_TIMEOUT_MINUTES JOB_STARTED; do
    printf '%s=%q\n' "$variable" "${!variable}"
  done >"$job_dir/job.settings"
}

# Prints the hosts of a target, one per line.
worker_hosts() {
  local pool_config="$repo_dir/pools/$1/ssh_config"
  if [ -f "$pool_config" ]; then sed -n 's/^Host //p' "$pool_config"; else printf '%s\n' "$1"; fi
}

# --- workers -----------------------------------------------------------------

start_on_workers() {
  local host hosts=() shard
  while read -r host; do hosts+=("$host"); done < <(worker_hosts "$JOB_TARGET")
  for host in "${hosts[@]:0:$JOB_SHARDS}"; do
    # shellcheck disable=SC2029 # these names expand here on purpose
    quiet_ssh "$host" "set -e; mkdir -p herdhost/runs/$JOB_ID
      find herdhost/runs -mindepth 1 -maxdepth 1 -mtime +$REMOTE_KEEP_DAYS -exec rm -rf {} +
      [ -d herdhost/repos/$JOB_PROJECT.git ] || git init -q --bare herdhost/repos/$JOB_PROJECT.git" </dev/null ||
      die "cannot prepare $host -- is it running? (herdhost pool list)" "$EXIT_NO_VERDICT"
    git push -q --no-verify "$host:herdhost/repos/$JOB_PROJECT.git" "$JOB_COMMIT:refs/herdhost/$JOB_ID" ||
      die "cannot send $JOB_COMMIT to $host" "$EXIT_NO_VERDICT"
    tar --no-xattrs -cf - -C "$job_dir" job.settings command.sh -C "$repo_dir" job-runner.sh |
      quiet_ssh "$host" "tar -xf - -C herdhost/runs/$JOB_ID" || die "cannot send the job to $host" "$EXIT_NO_VERDICT"
  done
  for ((shard = 1; shard <= JOB_SHARDS; shard++)); do
    host="${hosts[$(((shard - 1) % ${#hosts[@]}))]}"
    [ ! -f "$job_dir/job.json" ] || die "$JOB_ID was cancelled before it started" "$EXIT_NO_VERDICT"
    printf '%s\n' "$host" >"$job_dir/shard-$shard/machine"
    # setsid: the job outlives this connection and can be stopped as a group.
    quiet_ssh "$host" "cd herdhost/runs/$JOB_ID && mkdir -p shard-$shard &&
      { setsid nohup bash -lc 'echo \$\$ >shard-$shard/pid; bash job-runner.sh worker . $shard; echo \$? >shard-$shard/exit' \
        >shard-$shard/log 2>&1 </dev/null & }" </dev/null || die "cannot start shard $shard on $host" "$EXIT_NO_VERDICT"
  done
}

# Copies the log as it grows. A lost connection continues where it stopped.
follow_worker() {
  local shard="$1" directory="$job_dir/shard-$1" host remote received deadline status
  host="$(cat "$directory/machine")"
  remote="herdhost/runs/$JOB_ID/shard-$shard"
  : >>"$directory/log"
  deadline=$((SECONDS + RECONNECT_SECONDS))
  while :; do
    received="$(wc -c <"$directory/log" | tr -d ' ')"
    status=0
    quiet_ssh "$host" "cd $remote || exit $REMOTE_JOB_GONE
      tail -c +$((received + 1)) -f log & follower=\$!
      for _ in \$(seq $START_SECONDS); do [ ! -s pid ] || break; sleep 1; done
      while [ ! -s exit ]; do
        kill -0 \"\$(cat pid 2>/dev/null)\" 2>/dev/null || { sleep 2; [ -s exit ] || { kill \$follower; exit $REMOTE_JOB_GONE; }; }
        sleep 1
      done
      sleep 1; kill \$follower" </dev/null >>"$directory/log" 2>/dev/null || status=$?
    case "$status" in
      0) break ;;
      "$REMOTE_JOB_GONE") return 0 ;;
    esac
    [ "$(wc -c <"$directory/log" | tr -d ' ')" -eq "$received" ] || deadline=$((SECONDS + RECONNECT_SECONDS))
    [ "$SECONDS" -lt "$deadline" ] || return 0
    sleep 5
  done
  # The job is over, so its log is complete; the follower may have missed the end.
  received="$(wc -c <"$directory/log" | tr -d ' ')"
  quiet_ssh "$host" "tail -c +$((received + 1)) $remote/log" </dev/null >>"$directory/log" || true
  mkdir -p "$directory/results"
  quiet_ssh "$host" "tar -czf - -C $remote/results ." </dev/null | tar -xzf - -C "$directory/results" ||
    touch "$directory/results-incomplete"
}

cancel_worker() {
  local shard="$1" host
  host="$(cat "$job_dir/shard-$shard/machine")"
  # By session: `timeout` puts the command in a process group of its own.
  quiet_ssh "$host" "pkill -TERM -s \"\$(cat herdhost/runs/$JOB_ID/shard-$shard/pid)\"" </dev/null
}

# --- Latchkey ----------------------------------------------------------------

# Latchkey is outside our own machines, so each repository opts in, and files
# that look like credentials must be named one by one.
require_latchkey_consent() {
  local suspicious
  command -v latchkey >/dev/null || die "the Latchkey CLI is not installed: npm install -g @latchkeydev/cli"
  [ "$(git config --type=bool --default=false herdhost.latchkey)" = true ] ||
    die "this repository may not be sent to Latchkey; its owner allows it with: git config herdhost.latchkey true"
  suspicious="$(git ls-tree -r --name-only "$JOB_COMMIT" | grep -E "$CREDENTIAL_NAMES" |
    grep -vxF -f <(git config --get-all herdhost.allowFile || true) || true)"
  [ -z "$suspicious" ] || die "these committed files look like credentials:
$suspicious
If they hold no secret: git config --add herdhost.allowFile <path>"
}

start_on_latchkey() {
  local size="$1" budget="$2" context="$job_dir/context" bare="$job_dir/bare.git" shard options
  # A bundle carries the exact commit with its history; an upload of the
  # directory would drop .git and apply ignore rules.
  mkdir -p "$context"
  git init -q --bare "$bare"
  git push -q --no-verify "$bare" "$JOB_COMMIT:refs/heads/herdhost"
  git -C "$bare" bundle create -q "$context/source.bundle" refs/heads/herdhost
  rm -rf "$bare"
  cp "$job_dir/job.settings" "$job_dir/command.sh" "$repo_dir/job-runner.sh" "$context/"
  options=(--quiet --detach --context "$context" --size "$size" --batch "${LATCHKEY_BATCH:-$JOB_ID}"
    --timeout $(((JOB_TIMEOUT_MINUTES + LATCHKEY_SETUP_MINUTES) * 60)))
  [ -z "$budget" ] || options+=(--budget "$budget")
  for ((shard = 1; shard <= JOB_SHARDS; shard++)); do
    printf 'latchkey-%s\n' "$size" >"$job_dir/shard-$shard/machine"
    # Self-heal sends the output and files of a command that fails to an AI
    # provider. The verdict comes from the runner's exit line, so Latchkey never
    # has to see a failure.
    latchkey run "${options[@]}" "bash job-runner.sh latchkey . $shard || true" >"$job_dir/shard-$shard/latchkey-id" ||
      printf 'herdhost: Latchkey did not start shard %s\n' "$shard" >&2
  done
  rm -rf "$context"
}

follow_latchkey() {
  local directory="$job_dir/shard-$1" remote_id
  remote_id="$(cat "$directory/latchkey-id")"
  [ -n "$remote_id" ] || return 0
  # The runner's exit line is the verdict, so the CLI's own status adds nothing.
  latchkey logs "$remote_id" --follow >"$directory/log" 2>"$directory/latchkey-messages" || true
  latchkey status "$remote_id" --output json >"$directory/latchkey.json" 2>/dev/null || true
  ! grep -q '^\[latchkey-bash-wrapper\] .*sidecar POST' "$directory/log" ||
    printf 'warning: Latchkey treated shard %s as failed; self-heal may have sent its output to an AI provider\n' "$1" >&2
  take_results_from_log "$directory"
}

take_results_from_log() {
  local directory="$1" log="$1/log" expected archive="$1/results.tar.gz"
  expected="$(sed -n "s/^herdhost-results $JOB_ID begin //p" "$log" | tr -d '\r')"
  [ -n "$expected" ] || return 0
  sed -n "/^herdhost-results $JOB_ID begin /,/^herdhost-results $JOB_ID end/p" "$log" |
    grep -v '^herdhost-results ' | tr -d '\r' | openssl base64 -d >"$archive" 2>/dev/null || true
  if [ "$(openssl dgst -sha256 -r "$archive" | cut -d' ' -f1)" = "$expected" ]; then
    mkdir -p "$directory/results"
    tar -xzf "$archive" -C "$directory/results"
    sed "/^herdhost-results $JOB_ID begin /,/^herdhost-results $JOB_ID end/d" "$log" >"$log.short"
    mv "$log.short" "$log"
  else
    touch "$directory/results-incomplete"
  fi
  rm -f "$archive"
}

cancel_latchkey() { latchkey cancel "$(cat "$job_dir/shard-$1/latchkey-id")"; }

# --- verdict -----------------------------------------------------------------

transport() { if [ "$JOB_TARGET" = "$LATCHKEY" ]; then echo latchkey; else echo worker; fi; }

# The machine is written down before a shard starts, so without one nothing runs.
has_machine() { [ -s "$job_dir/shard-$1/machine" ]; }

count_lines() { grep -c "$1" "$2" 2>/dev/null || true; }

# Prints "<verdict> <exit code or -> <reason>". One start and one exit line, or
# there is no verdict: a rerun by the service would leave more than one.
judge_shard() {
  local shard="$1" directory="$job_dir/shard-$1" log="$job_dir/shard-$1/log" code
  local line="^herdhost-job $JOB_ID shard $shard"
  if ! has_machine "$shard"; then
    echo "no-verdict - its submission was interrupted before it reached a machine"
  elif [ ! -s "$log" ]; then
    echo "no-verdict - no log came back"
  elif grep -q '^\[latchkey\] .*self-heal' "$log"; then
    echo "no-verdict - Latchkey self-heal changed or reran the job; turn it off for the workspace"
  elif grep -q "$line setup-failed" "$log"; then
    echo "no-verdict - the machine could not prepare or finish the job; see the end of the log"
  elif [ "$(count_lines "$line start" "$log")" != 1 ] || [ "$(count_lines "$line exit [0-9]" "$log")" != 1 ]; then
    echo "no-verdict - the job did not run exactly once to its end"
  elif [ -e "$directory/results-incomplete" ]; then
    echo "no-verdict - the result files did not come back whole"
  else
    code="$(sed -n "s/$line exit \([0-9]*\).*/\1/p" "$log")"
    case "$code" in
      0) echo "passed 0 -" ;;
      124 | 137) echo "failed $code stopped by the time limit or killed" ;;
      *) echo "failed $code -" ;;
    esac
  fi
}

finish_job() {
  local shard verdict code reason overall=passed
  local finished shards='[]'
  finished="$(now_utc)"
  for ((shard = 1; shard <= JOB_SHARDS; shard++)); do
    read -r verdict code reason <<<"$(judge_shard "$shard")"
    shards="$(jq -c --argjson shard "$shard" --arg machine "$(cat "$job_dir/shard-$shard/machine" 2>/dev/null || true)" \
      --arg verdict "$verdict" --arg code "$code" --arg reason "$reason" \
      '. + [{shard: $shard, machine: $machine, verdict: $verdict,
             exit_code: ($code | tonumber? // null), reason: (if $reason == "-" then null else $reason end)}]' <<<"$shards")"
    printf 'shard %s  %-10s  exit %-3s  %s\n' "$shard" "$verdict" "$code" "${reason#-}" >&2
    if [ "$verdict" != passed ]; then
      [ -t 1 ] || tail -n "$FAILURE_LINES" "$job_dir/shard-$shard/log" 2>/dev/null || true
      printf '         log: %s\n' "$job_dir/shard-$shard/log" >&2
    fi
    case "$verdict" in
      failed) overall=failed ;;
      no-verdict) [ "$overall" = failed ] || overall=no-verdict ;;
    esac
  done
  jq -n --arg id "$JOB_ID" --arg project "$JOB_PROJECT" --arg commit "$JOB_COMMIT" --arg target "$JOB_TARGET" \
    --arg fresh "$JOB_FRESH" --arg exclusive "${JOB_EXCLUSIVE:-no}" --rawfile command "$job_dir/command.sh" --arg started "$JOB_STARTED" \
    --arg finished "$finished" --arg verdict "$overall" --argjson shards "$shards" \
    '{id: $id, project: $project, commit: $commit, target: $target, fresh: ($fresh == "yes" or $target == "latchkey"), exclusive: ($exclusive == "yes"),
      command: ($command | rtrimstr("\n")), started: $started, finished: $finished, verdict: $verdict, shards: $shards}' \
    >"$job_dir/job.json"
  step "$JOB_ID: $overall ($job_dir)"
  case "$overall" in
    passed) return 0 ;;
    failed) return "$EXIT_JOB_FAILED" ;;
    *) return "$EXIT_NO_VERDICT" ;;
  esac
}

# --- commands ----------------------------------------------------------------

job_run() {
  local target="" commit=HEAD size=large budget="" detach=no
  JOB_NAME=job JOB_SHARDS=1 JOB_TIMEOUT_MINUTES="$DEFAULT_TIMEOUT_MINUTES" JOB_WORKSPACE="" JOB_FRESH=no JOB_EXCLUSIVE=no
  while [ $# -gt 0 ]; do
    case "$1" in
      --on | --commit | --name | --shards | --timeout | --workspace | --size | --budget)
        [ $# -ge 2 ] || die "$1 needs a value" "$EXIT_USAGE"
        case "$1" in
          --on) target="$2" ;;
          --commit) commit="$2" ;;
          --name) JOB_NAME="$2" ;;
          --shards) JOB_SHARDS="$2" ;;
          --timeout) JOB_TIMEOUT_MINUTES="$2" ;;
          --workspace) JOB_WORKSPACE="$2" ;;
          --size) size="$2" ;;
          --budget) budget="$2" ;;
        esac
        shift
        ;;
      --fresh) JOB_FRESH=yes ;;
      --exclusive) JOB_EXCLUSIVE=yes ;;
      --detach) detach=yes ;;
      --) shift; break ;;
      *) die "unexpected argument: $1 (the command goes after --)" "$EXIT_USAGE" ;;
    esac
    shift
  done
  [ -n "$target" ] || die "job run needs --on latchkey, a pool or a host" "$EXIT_USAGE"
  [ $# -ge 1 ] || die "job run needs a command after --" "$EXIT_USAGE"
  [[ "$JOB_NAME" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die "--name must be lowercase letters, digits and dashes" "$EXIT_USAGE"
  [[ "$JOB_SHARDS" =~ ^[1-9][0-9]?$ ]] && [ "$JOB_SHARDS" -le "$MAX_SHARDS" ] ||
    die "--shards must be 1 to $MAX_SHARDS" "$EXIT_USAGE"
  [[ "$JOB_TIMEOUT_MINUTES" =~ ^[1-9][0-9]{0,3}$ ]] || die "--timeout must be a number of minutes" "$EXIT_USAGE"
  [[ "$target" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "not a target: $target" "$EXIT_USAGE"
  [ "$target" != "$LATCHKEY" ] || [ "$JOB_EXCLUSIVE" = no ] || die "--exclusive is for workers" "$EXIT_USAGE"
  [ "$target" != "$LATCHKEY" ] || [ $((JOB_TIMEOUT_MINUTES + LATCHKEY_SETUP_MINUTES)) -le "$LATCHKEY_MAX_MINUTES" ] ||
    die "Latchkey allows at most $((LATCHKEY_MAX_MINUTES - LATCHKEY_SETUP_MINUTES)) minutes" "$EXIT_USAGE"

  local checkout common_dir
  checkout="$(git rev-parse --show-toplevel)" || die "run this inside a git repository" "$EXIT_USAGE"
  JOB_COMMIT="$(git rev-parse --verify --quiet "$commit^{commit}")" || die "no commit $commit" "$EXIT_USAGE"
  # Every worktree of a repository shares one name, and so one copy on a worker.
  common_dir="$(cd "$(git rev-parse --git-common-dir)" && pwd -P)"
  JOB_PROJECT="$(basename "${common_dir%/.git}" .git)"
  [ -n "$JOB_WORKSPACE" ] || JOB_WORKSPACE="$(basename "$checkout")"
  [[ "$JOB_PROJECT/$JOB_WORKSPACE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]] ||
    die "project and workspace names may hold letters, digits, dots, dashes and underscores" "$EXIT_USAGE"
  [ "$target" != "$LATCHKEY" ] || require_latchkey_consent
  [ "$commit" != HEAD ] || [ -z "$(git status --porcelain --untracked-files=no)" ] ||
    printf 'herdhost: uncommitted changes are not part of this job\n' >&2

  JOB_TARGET="$target" JOB_STARTED="$(now_utc)"
  JOB_ID="$JOB_NAME-$(date -u +%Y%m%d-%H%M%S)-$(openssl rand -hex 3)"
  job_dir="$jobs_dir/$JOB_ID"
  local shard
  for ((shard = 1; shard <= JOB_SHARDS; shard++)); do mkdir -p "$job_dir/shard-$shard"; done
  printf '%s\n' "$*" >"$job_dir/command.sh"
  write_job
  step "$JOB_ID: ${JOB_COMMIT:0:12} on $target, $JOB_SHARDS shard(s)"
  if [ "$target" = "$LATCHKEY" ]; then start_on_latchkey "$size" "$budget"; else start_on_workers; fi
  if [ "$detach" = yes ]; then printf '%s\n' "$JOB_ID"; else follow_job; fi
}

follow_job() {
  local shard
  become_only_follower
  if [ -f "$job_dir/job.json" ]; then finish_job; return; fi
  if [ "$JOB_SHARDS" -eq 1 ] && [ -t 1 ]; then
    : >>"$job_dir/shard-1/log"
    tail -n +1 -f "$job_dir/shard-1/log" > >(sed '/^herdhost-results .* begin /,/^herdhost-results .* end/d') &
    local viewer=$!
    "follow_$(transport)" 1
    sleep 1
    kill "$viewer" 2>/dev/null || true
    wait "$viewer" 2>/dev/null || true
  else
    for ((shard = 1; shard <= JOB_SHARDS; shard++)); do "follow_$(transport)" "$shard" & done
    wait
  fi
  finish_job
}

job_wait() {
  [ $# -eq 1 ] || die "job wait needs one job" "$EXIT_USAGE"
  load_job "$1"
  has_machine 1 || [ -f "$job_dir/job.json" ] ||
    die "$1 has not reached a machine; if its submission was interrupted, close it with: herdhost job cancel $1" "$EXIT_NO_VERDICT"
  follow_job
}

# Two processes following one job would write its log twice. The later one
# waits; if the first was killed, the later one takes over.
become_only_follower() {
  local lock="$job_dir/follower" owner
  while ! (set -o noclobber && echo "$$" >"$lock") 2>/dev/null; do
    owner="$(cat "$lock" 2>/dev/null || true)"
    if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -f "$lock"; else sleep 1; fi
  done
  # shellcheck disable=SC2064 # the path of this job, not of a later one
  trap "rm -f '$lock'" EXIT
}

job_cancel() {
  [ $# -eq 1 ] || die "job cancel needs one job" "$EXIT_USAGE"
  load_job "$1"
  local shard failed=no
  if ! has_machine 1; then
    [ -f "$job_dir/job.json" ] || finish_job || true
    return 0
  fi
  for ((shard = 1; shard <= JOB_SHARDS; shard++)); do
    has_machine "$shard" || continue
    "cancel_$(transport)" "$shard" || failed=yes
  done
  [ "$failed" = no ] || die "some shards could not be cancelled; they may have ended already"
}

job_list() {
  [ -d "$jobs_dir" ] || return 0
  local directory
  for directory in "$jobs_dir"/*/; do
    [ -f "$directory/job.settings" ] || continue
    if [ -f "$directory/job.json" ]; then
      jq -r '[.started, .verdict, .target, .commit[0:12], .id] | @tsv' "$directory/job.json"
    else
      # shellcheck source=/dev/null
      (. "$directory/job.settings" && printf '%s\tunfinished\t%s\t%s\t%s\n' "$JOB_STARTED" "$JOB_TARGET" "${JOB_COMMIT:0:12}" "$JOB_ID")
    fi
  done | sort | column -t
}

job() {
  local dependency
  for dependency in git jq openssl; do
    command -v "$dependency" >/dev/null || die "$dependency is not installed"
  done
  [ $# -ge 1 ] || { job_usage >&2; exit "$EXIT_USAGE"; }
  local subcommand="$1"
  shift
  case "$subcommand" in
    run) job_run "$@" ;;
    wait) job_wait "$@" ;;
    cancel) job_cancel "$@" ;;
    list) job_list "$@" ;;
    -h | --help | help) job_usage ;;
    *) job_usage >&2; die "unknown job command: $subcommand" "$EXIT_USAGE" ;;
  esac
}
