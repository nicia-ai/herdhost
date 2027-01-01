# Compute for agents

How projects here give agents more compute than one laptop has. Agents stay
where they are. Only the work moves, one commit at a time.

```sh
herdhost job run --on builder -- 'cargo test -p my-crate'
herdhost job run --on latchkey --shards 8 --name gate -- './scripts/gate.sh'
```

## Where work goes

| Work | Target | Why |
| --- | --- | --- |
| Build, run a few tests, repeat | a kept pool (`builder`) | build output stays between jobs |
| Full gates, many seeds, fault tests | `latchkey`, in shards | a new machine for every shard |
| Many shards of a repository that may not leave our account | a temporary pool | same command, our own machines |
| Benchmarks and timings | `--exclusive` on a worker, or a pool of one | shared machines give false numbers |
| macOS behaviour | the Mac | the others are Linux |

A gate that decides a merge runs on `latchkey`, on a new pool, or with
`--fresh`. A kept workspace holds ignored files from earlier jobs, and those
can make a broken commit pass.

## What a job promises

- **One exact commit.** Uncommitted work is never sent. The runner checks that
  the workspace is that commit and unchanged before it starts.
- **One run.** Nothing is retried. A start line and an exit line must each
  appear exactly once in the log; otherwise there is no verdict. This also
  catches a service that reruns a failed step.
- **Three outcomes.** `0` passed, `1` failed, `75` no verdict: the machine, the
  network or the service failed. Never report 75 as a pass or as a failure of
  the code. The command's own exit code is in the record.
- **A record.** `~/.local/state/herdhost/jobs/<job>/` holds `job.json` (commit,
  command, machine, verdict per shard), each log, and the files the command
  wrote to `$HERDHOST_RESULTS`.

A lost connection does not stop a job: `herdhost job wait <job>` continues.

## Roles

| Role | Does |
| --- | --- |
| Implementer or reviewer | `herdhost job run`, and reads `job.json` |
| Orchestrator | chooses target, shards and budget; never repeats a failed job until it passes |
| Compute agent | `herdhost pool ...`, budgets, clean-up |

`herdhost job` is a script on purpose. An agent between the caller and the
machine adds waiting and can report a result wrongly. Only pools need judgement
and cloud credentials, and only the compute agent holds those.

## Set up a project

1. Make the test command shardable. Read `$HERDHOST_SHARD` (from 1) and
   `$HERDHOST_SHARDS`; `cargo nextest run --partition count:$HERDHOST_SHARD/$HERDHOST_SHARDS`
   and `vitest --shard=$HERDHOST_SHARD/$HERDHOST_SHARDS` do so directly.
2. Pin tools in the repository, and install missing ones in a set-up script the
   command calls first. A Latchkey machine is a plain Ubuntu 24.04.
   On a kept machine, put pinned versions beside the machine's own, never over
   them: `~/tools/<tool>-<version>/`, with links in `~/tools/<project>/bin`.
   Check each download against its published checksum. The job starts with
   `export PATH="$HOME/tools/<project>/bin:$PATH"`.
3. Check that every test ran: sum the counts of all shards and compare with the
   expected number. A filter that matches nothing also exits 0.
4. For Latchkey, the repository's owner allows it once per clone:

   ```sh
   git config herdhost.latchkey true
   git config --add herdhost.allowFile packages/worker/.npmrc   # committed, holds no secret
   ```

## Workers

`herdhost pool up` makes them; see `herdhost pool help`.

```sh
export AWS_PROFILE=<profile>
herdhost pool up builder 1 --keep --type c7i.8xlarge
herdhost pool start builder        # after it stopped
herdhost pool up shards 8 --spot --hours 2
```

- A kept pool stops after 30 minutes without a job or an SSH session, after 12
  hours at a time, and will not start past its monthly hours (80). Its disk is
  billed while it is stopped. `pool down` deletes it. The monthly count starts
  again if the pool is made again, so also set an AWS budget alert.
- The 12-hour stop does not wait for jobs. Every job prints when the machine stops
  and warns if its timeout reaches past that. A job without an exit line has no
  verdict. Before a long series, check the time left and run `pool start` after
  the stop.
- Each checkout gets its own workspace, named after its directory. Two jobs in
  one workspace wait for each other.
- A machine runs one job per 8 CPUs; others wait. `HERDHOST_SLOTS` in the
  worker's login environment changes that.
- `--exclusive` is for timings: the job waits until all others have ended, and
  later ones wait for it. If the machine is not free within 15 minutes it gives
  up without a verdict and names the jobs that still run. Build in an ordinary
  job with the same `--workspace` first, so that nobody waits for a compiler. It
  cannot see work that was started without `herdhost job`.
- Keep a job under 15 minutes where you can, and split a long series into
  several jobs: a timing job only gets the machine once the others have ended.
- Large builds wait for the disk before they run out of CPUs: many test programs
  are linked at once. A job on a worker therefore builds with
  `CARGO_BUILD_JOBS=8`, its share of the CPUs, and without debug information.
  Set the `CARGO_...` variable in the command to change that; debug information
  can turn 5 GB of build output into 75 GB. `cat /proc/pressure/io` shows
  whether a build waits.
- Nothing limits a job's memory. Keep to the job's share, about 14 GB on a
  machine with 2 GB per CPU, and give containers a `--memory` limit. One job
  above its share can stop every other job and SSH.
- Containers started with `docker run` or `podman run` end with the job, also when
  it is cancelled or runs out of time. Those of `docker compose` do not, because
  another process starts them: end them in the command.
- Build output in a workspace is a cache. A job that finds less than 40 GiB free
  first removes `/tmp/miniflare-*` directories in which nothing changed for 6
  hours, which stopped test runs leave behind. Then it removes
  the ignored files of the workspaces that were idle longest, and so does
  a running job below 20 GiB, after printing the largest workspaces. If that is
  not enough, or the disk is full when a command fails, the job has no verdict.
- Compiled Rust crates are shared between workspaces through sccache.

## Latchkey

- **Turn self-heal off for the workspace.** When a command exits non-zero, it
  sends the end of the output and up to four uploaded files to an AI provider,
  keeps a record for 90 days, and may rerun the command and turn it green. There
  is no switch for one job.
- `herdhost job` also keeps failures away from it: on Latchkey the command
  always exits 0, and the verdict comes from the exit line in the log. So
  Latchkey's own pages show every finished job as passed; read `job.json`.
- A `sidecar POST ... /diagnose` line in a log means that Latchkey saw a failure.
  `herdhost job` warns about it. An empty `heals` in `latchkey.json` does not
  show that nothing was sent: attempts that gave up are missing there.
- To cap what one agent spends, give it a batch:
  `latchkey budget set agent-a 10 --max-concurrent 5`, then
  `export LATCHKEY_BATCH=agent-a`. The budget is for the batch's whole life and
  an API key cannot raise it, so use a new name for each period.
- The commit travels as a git bundle with its full history, because a plain
  upload leaves out `.git` and applies ignore rules. Files deleted in later
  commits are therefore included. The name check covers only the commit's own
  files, not the history.
- One-off jobs return only a log, so result files travel inside it: at most
  8 MiB compressed per shard. Write reports there, not build output.
- `latchkey cache save` and `restore` share files between jobs for 14 days, for
  example one build for many test shards. A miss does not fail the job, so check
  what was restored. A cached build is not a clean build.
- Limits: 180 minutes per job with set-up, 16 CPUs, Linux x86-64 only, and the
  plan's number of jobs at once, shared by the whole workspace.
- `--budget <dollars>` stops one shard at that cost. `--size` chooses the machine.

## Secrets

Commands and logs are stored. Never put a secret in a command. There is no
option to pass one: give a worker a cloud role, or keep such tests elsewhere.
