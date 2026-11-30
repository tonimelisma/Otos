# 0070. CI tests each tree once, and a pull request need not be up to date with main

- Status: accepted
- Date: 2026-11-29

Supersedes two parts of [ADR 0062](0062-release-overlaps-ci-and-main-skips-a-tested-tree.md):
its decision 1 (the ruleset's strict up-to-date policy and the update-branch step) and its
decision 2 (only a push to `main` may skip the shards, proved by the merged pull request's head).
ADR 0062's release beside CI, the Build Cache workflow and the disk image format stand.

## Context and problem

ADR 0062 made the push to `main` skip the `Build And Test` shards by requiring every pull request
to be up to date with `main` before it merged. That moved the cost onto the pull requests. In
the week before this decision: 17 pull request branches had 61 pull request CI runs, about 630
runner-minutes. 19 of those runs tested an update-branch merge commit, at about 17 minutes each
from the update to `CI gate`, which bought nothing a test on `main` after the merge would not;
and 16 re-ran the whole suite on a commit already tested, because a pull request's description
was edited (`pull_request: edited` re-runs every job, so the body checks always describe the
newest body). Every session paid the wait: a merge waited for an update, a fresh 17-minute
run, and often another update when `main` moved again meanwhile.

## Decision drivers

- Nothing is published before `CI gate` passed on the exact tree that ships (ADR 0059).
- No verification is lost: every tree that reaches `main` passed a `CI gate`, on its pull
  request or on `main` itself.
- CI never tests the same tree twice; the weekly run still tests an unchanged tree for rot.
- No merge waits on work that proves nothing new.
- The repository belongs to a personal GitHub account, not an organization.

## Considered options

### Keep the strict policy (ADR 0062 as it was)

- Good: the push to `main` always skips the shards; nothing changes.
- Bad: every pull request behind `main` pays an update and a full run (19 runs of about
  17 minutes each in one week), and a busy `main` can make a pull request chase it.
  Description edits still re-run everything (16 runs).
- Failure modes: two sessions merging at once keep invalidating each other's runs.

### GitHub's merge queue

- Good: each merge group is tested once against the `main` it lands on, without a branch
  update.
- Bad: unavailable. Merge queues require a repository owned by an organization; this one is a
  personal account's.
- Failure modes: none to weigh.

### A third-party merge queue (a hosted service or bot)

- Good: queue semantics on a personal repository.
- Bad: a new service with write access to `main` and its own outage modes, a second owner of
  when merges happen, and a dependency that needs its own ADR (ADR 0001); for a repository
  that merges a few pull requests a day, a queue's batching saves little.
- Failure modes: the bot is down and nothing merges, or it merges on its own reading of the
  checks.

### Drop strict, skip any tree that already passed, and test on main what its pull request did not (chosen)

- Good: a pull request merges as soon as its own `CI gate` is green. A description edit or a
  re-run of a tested tree costs the Ubuntu jobs only. A push to `main` whose tree equals the
  pull request's last tested merge commit (`main` did not move) skips the shards as before; one
  whose `main` moved runs them once, on the tree that actually shipped.
- Bad: a regression that only the combination of two pull requests shows reaches `main` before
  CI on `main` catches it, instead of on the second pull request.
- Failure modes: that combination makes `main`'s push run red; the release waits for that run's
  `CI gate` and publishes nothing, and a red `main` is fixed before new work (CLAUDE.md, "Git,
  CI and PRs"). A lost or expired proof artifact only costs a full run.

## Decision

1. `main`'s ruleset has `strict_required_status_checks_policy: false`; every other rule stays
   (pull request required, squash only, `CI gate` required, no force-push or deletion, no
   bypass). `script/stage pre-merge` waits for `CI gate` and never updates the branch.
2. A passing `CI gate` uploads the artifact `ci-passed-<tree>` (the run id, kept 30 days), where
   `<tree>` is the tree the run checked out: on a pull request, GitHub's merge commit with
   `main`; on a push, the commit.
3. `Already Tested` (`script/ci-tested-tree <event>`, the shared kit's script) checks out
   exactly as the shards do, and prints `tested=true` when an unexpired `ci-passed-<tree>` from
   this repository (not a fork) exists. The shards then skip. A scheduled run and a dispatch
   always run everything. The gate also requires `Already Tested` itself to have succeeded, so
   a failed lookup can never pass as a skip.
4. CI's concurrency cancels superseded runs on pull requests only; runs on `main` always
   finish, so every `main` commit gets the `CI gate` its release waits for.
5. The release is unchanged from ADR 0062: it waits for the push run's `CI gate` on the commit
   it builds (`script/ci-gate.sh`). That gate passes with the shards skipped only when the tree
   already passed, and after running them otherwise, so what ships is always a tree a `CI gate`
   passed.
6. Sessions run locally only the suites they wrote or touched (`script/check.sh --only
   <Suite>` on a Mac) and the fast gates; the full tiers run in CI. The time budget of ADR 0044
   item 13 still counts from the moment a commit is ready to push until CI's `CI gate`.

The old script, ci-tested-tree.sh, which proved a push by its merged pull request's head and
relied on the strict policy, is deleted; one mechanism decides every skip.

## Consequences

- A pull request is never updated only to merge; merging two pull requests in a row costs one
  run each, plus one run on `main` when `main` moved between a pull request's last run and its
  merge.
- A description edit costs about two minutes of Ubuntu jobs instead of a full run.
- When `main` moved, merge to release waits for the shards on `main` (about 17 minutes)
  instead of about seven.
- A combination regression is caught on `main`, not on the pull request; `main` red is fixed
  first and nothing is released from it.

## Confirmation

- `script/ci-tested-tree self-test` (a fast gate of `script/check.sh` and CI's repo-shape job)
  holds the decision: a tested tree skips, an untested one runs, a scheduled or dispatched run
  always runs, no tree never skips.
- Each `Already Tested` job logs `op=ci.tested result=… reason=… tree=… passedInRun=…`.
- The ruleset's `strict_required_status_checks_policy` reads `false`
  (`gh api repos/tonimelisma/Otos/rulesets/<id>`).
- Each release logs `op=ci.gate outcome=success` before `op=release phase=published`.

## Retirement proof

Retired if the repository moves to an organization and a merge queue tests each merge group
once, or if combination regressions on `main` become frequent enough that testing each pull
request against the newest `main` saves more than it costs, shown by the red `main` runs.

## Reversal plan

Turn the ruleset's strict policy back on, restore update-branch in `script/stage pre-merge`,
and keep `script/ci-tested-tree` (it still skips the up-to-date merge's push run). One pull
request and one ruleset change.
