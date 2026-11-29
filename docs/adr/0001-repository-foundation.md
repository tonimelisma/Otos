# 0001. Repository Foundation

- Status: accepted
- Date: 2026-06-09

## Context and problem

Otos is beginning as a fresh native macOS app. The foundation must prevent old
architecture, compatibility shims, and unverifiable work from becoming normal.

## Decision drivers

- No old architecture or compatibility shims become normal.
- Every claim about the work is verifiable: runnable checks and enforceable PR expectations.
- Instrumentation conventions and fixture provenance exist in code before product features.
- Remote CI stays useful and runner-available.

## Considered options

### Complete Foundation (chosen)

- Good: creates a durable workflow.
- Good: makes local evidence and CI expectations explicit.
- Good: establishes fixture provenance and telemetry rules immediately.
- Bad: larger first diff.
- Bad: requires keeping scripts aligned with Xcode beta.
- Failure modes: the scripts drift from Xcode beta and a check fails for a reason unrelated
  to the change under test.

### Minimal Documentation

- Good: small.
- Good: fast to add.
- Bad: does not create runnable local checks.
- Bad: does not make PR expectations enforceable.
- Bad: does not establish instrumentation conventions in code.
- Failure modes: unverifiable work and drift become normal, the problem this ADR exists to
  prevent.

## Decision

Use a comprehensive foundation with CLAUDE.md, spec and ADR templates, local
scripts, fast remote CI, a shared Xcode scheme, fixture provenance, and
instrumentation facade before product features are implemented.

Remote CI stays useful and runner-available: checkout sanity, workflow YAML,
text hygiene, script inventory, and lint. Xcode 27 build/test proof runs in CI on
GitHub's hosted `xcode-27` runner (ADR 0061).

## Consequences

Every future increment has a clear path: spec, ADR when needed, implementation,
instrumentation, Xcode verification, fast remote CI, and PR evidence. This
raises the upfront bar, but it prevents drift.

## Confirmation

- CI (`.github/workflows/ci.yml`) runs the foundation's checks on every pull request:
  Checkout Sanity, Workflow YAML And Script Shape (`script/ci-repo-shape.sh`), Text Hygiene
  (`script/ci-text-hygiene.sh`, `script/requirements-authority-check.sh`,
  `script/time-guard.sh`), Process (`script/process-check`, `script/pr-check`), SwiftFormat
  And SwiftLint (`script/lint.sh`) and Build And Test (Xcode 27), all required by `CI gate`.
- `script/process-check` fails when a `Validates:` tag names no requirement, a requirement has
  no test, or a doc link or cited path does not resolve; `script/pr-check` fails when a pull
  request's description misses a template heading or a `fix` changes no test.
- Review rule: a new third-party dependency without an ADR that records its alternatives and
  trade-offs is refused (CLAUDE.md).

## Retirement proof

A superseding ADR that shows a lighter workflow keeps every increment verifiable: the same
failures (an untested requirement, a broken doc link, an unlinted change, a dependency with no
recorded trade-offs) are still caught before merge.

## Reversal plan

If this foundation becomes too heavy, revise CLAUDE.md and the scripts through a
new ADR. Do not silently bypass the workflow.
