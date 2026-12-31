---
name: herdhost-compute
description: Run builds, tests, gates or benchmarks on remote Linux machines instead of this one, with `herdhost job` (a kept EC2 builder, temporary EC2 pools, or Latchkey). Use when a build or test suite is slow, when work should run in parallel shards, when this machine is busy or low on disk, or when a check must run on a clean machine at one exact commit.
---

# Remote compute with herdhost

Run a command on one commit elsewhere and get a verdict you can trust.
Run it from inside your project.

```sh
herdhost job run --on builder -- 'cargo test -p my-crate'                    # quick, warm
herdhost job run --on latchkey --shards 8 --name gate -- './scripts/gate.sh'  # clean, parallel
```

## Choose a target

- Editing and testing again and again: `--on builder`.
- Full suite, seeds, fault tests, merge gates: `--on latchkey --shards N`, or
  `--on <host> --fresh`. A gate must not run in a kept workspace without `--fresh`.
- Timings: `--exclusive` on a worker. It waits for running jobs and holds back
  later ones, so build in an ordinary job first. Never Latchkey.
- macOS behaviour: this Mac.

## Rules

1. Commit first. Only the commit runs; uncommitted work is not sent.
2. Exit `0` passed, `1` failed, `75` no verdict. 75 says nothing about the code:
   report it as "no verdict" with the reason.
3. Never run a failed job again to get a pass. If you suspect a flaky test, say
   so and show both logs.
4. Report the job name, the commit, and the test counts from the log. "Exit 0"
   alone does not show that any test ran.
5. Do not put secrets in the command.
6. Use as many shards as the suite needs, not the maximum: other agents share
   the limit.
7. Do not run `herdhost pool`, change `herdhost.latchkey` or add
   `herdhost.allowFile` entries unless the user asked you to. If the builder is
   stopped or a repository is not allowed, say so and ask.

## Long jobs

```sh
job="$(herdhost job run --on latchkey --detach --name gate -- './scripts/gate.sh')"
herdhost job wait "$job"
herdhost job cancel "$job"
```

Files the command writes to `$HERDHOST_RESULTS` arrive in
`~/.local/state/herdhost/jobs/<job>/shard-N/results/`, beside `log`. Read
`job.json` there for the verdict of every shard.

Options: `herdhost job help`. Background and project set-up: `docs/compute.md`
beside the `herdhost` script (`readlink -f "$(command -v herdhost)"`).
