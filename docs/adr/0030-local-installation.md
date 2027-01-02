# 0030. The installed app is a debuggable Debug build with its own identity

- Status: accepted
- Date: 2026-10-01

## Context and problem

Otos is used day to day from `/Applications`, not only launched by scripts. Every
problem met there must stay fully diagnosable by the agent: debugger and
Instruments attach, every `#if DEBUG` diagnostic, and logs readable after the fact.
Dev builds keep running alongside it, from branches whose catalog schema may be
newer than the installed app's. The Store refuses a future schema without erasing
it (ENR-004), so two builds sharing one Application Support folder would let an
unmerged branch lock the installed app out of its own catalog. Two processes on one
catalog would also give one database two `CatalogStore` owners.

## Decision drivers

- Every problem met in the installed app stays diagnosable: lldb and Instruments attach,
  `#if DEBUG` diagnostics run, logs persist.
- The installed app's catalog is never locked out by a dev build's newer schema (ENR-004), and
  one catalog has one `CatalogStore` owner.
- The window's hot paths run optimized.
- Installing never interrupts an import, a reorganization, an eject or an export.

## Considered options

### A Debug build compiled with `-O`, under its own bundle id (chosen)

- Good: optimized, keeps `get-task-allow` and every `#if DEBUG` path; its data, preferences
  and TCC grants are apart from dev builds'.
- Bad: a dev catalog starts empty unless seeded; the tests cannot share the `-O` build (the
  Swift 6 compiler crashed compiling the test target at `-O`).
- Failure modes: a build without `get-task-allow` or with the wrong identity is refused by the
  install's checks.

### Release build

- Good: optimized.
- Bad: drops `get-task-allow` and `#if DEBUG` diagnostics. A Debug build compiled with `-O` is
  optimized and keeps both.
- Failure modes: a problem in the installed app cannot be attached to or traced.

### An unoptimized Debug build

- Good: kept every diagnostic.
- Bad: its Swift work was six to ten times the optimized build's on the window's hottest path
  (Decision).
- Failure modes: the window's own Swift work is most of a click.

### `xcodebuild archive` + dSYM archive

- Good: the standard distribution path, with symbols archived.
- Bad: cannot keep `get-task-allow` (measured).
- Failure modes: lldb and `xctrace` cannot attach.

### One shared identity

- Good: one data folder, no seeding.
- Bad: schema lock-out and two catalog owners (Context and problem).
- Failure modes: an unmerged branch locks the installed app out of its own catalog.

### Developer ID signing and notarization

- Good: the app would run on other Macs.
- Bad: needed only for other Macs; a locally built app carries no quarantine flag.
- Failure modes: none the ADR records beyond the cost.

### Installing by hand after each merge

- Good: no release pipeline.
- Bad: a cloud session cannot, so every merge from one becomes an owner step. How the app
  updates instead is ADR 0059's decision.
- Failure modes: the installed app falls behind `main`.

## Decision

- **Two identities.** The app target's bundle id is
  `net.melisma.Otos$(OTOS_BUNDLE_ID_SUFFIX)`. Debug sets the suffix to `.dev`;
  `script/install.sh` builds with it empty. Data locations already derive from the
  bundle id (ADR 0020), so the installed app owns
  `~/Library/Application Support/net.melisma.Otos` and its preferences and TCC
  grants, and dev builds own `net.melisma.Otos.dev`. The log subsystem stays the
  constant `net.melisma.Otos` (ADR 0015) for both.
- **Debug, built — not archived.** `script/install.sh` runs a plain Debug
  `xcodebuild build` into `build/InstallDerivedData`. Debug keeps
  `com.apple.security.get-task-allow`, without which hardened runtime blocks lldb
  and `xctrace` attach. `xcodebuild archive` was measured to strip that entitlement
  even when an explicit entitlements file sets it, so an archive cannot produce a
  debuggable app. It compiles with `SWIFT_OPTIMIZATION_LEVEL=-O`. That is still the Debug
  configuration, so `get-task-allow` (checked by the install) and every `#if DEBUG` path
  stay; only the code is optimized. Unoptimized, the window's own Swift work was most of
  a click. On a generated reference-shaped catalog, All Media's order read took about
  1.8 s unoptimized and 0.2 s at `-O`: the rows 0.65–0.76 s against 0.07 s, the stack rule
  0.25–0.39 s against 0.02 s, the collapse 0.2–0.55 s against 0.04 s, the position index
  0.23–0.33 s against 0.02 s (`docs/research/2026-11-16-window-reads-reference-catalog.md`). Dev builds and
  the tests stay unoptimized: the Swift 6 compiler crashed compiling the test target at
  `-O`. The build disables code coverage (Xcode 27 enables it for Debug
  by default; the instrumented binary writes `default.profraw` into its working
  directory) and the preview debug dylib. `CFBundleVersion` is the commit count of
  the installed commit; the install refuses a dirty tree, and refuses a build whose
  tree changed during it. One install runs at a time: a second waits for the first to
  exit, then builds its own HEAD (ADR 0044's build-folder hold).
- **Symbols live with the build.** A build made on the Mac (`script/install.sh`) keeps its
  debug map, which points at object files in `build/InstallDerivedData`; only the next
  install overwrites them. A build Sparkle installed was made on CI (ADR 0059), and its
  release carries its dSYMs: `script/installed-symbols.sh` fetches the installed build's into
  `build/InstalledSymbols/`, where lldb and Instruments find them by UUID.
- **Logs persist.** `Config/Otos-Info.plist` carries an `OSLogPreferences` profile
  (`man 5 os_log`) enabling and persisting `.debug` and above for the subsystem.
- **Installing never interrupts work.** While an import or a reorganization is in flight
  (ADR 0020's busy predicate), `script/install.sh` stops and reports `phase=pending`; a
  Sparkle update is held in the app until no import, reorganization, eject or export is
  (`OperationalWork`, ADR 0059). Otherwise the app is quit normally, never killed, its
  bundle replaced, and it is opened again.
- **One bundle carries the product identity.** The install moves the built
  bundle into `/Applications` rather than copying it, and unregisters every other
  LaunchServices registration of `net.melisma.Otos`. Otherwise a launch by bundle
  id can start a stale build against the installed app's catalog: on 2026-10-01 a
  Sep 22 Xcode build did, and its import failed with `database is locked` beside
  the running installed app.
- **The installed app updates itself.** Every `main` commit whose CI passed is built by
  the same recipe on CI, signed with the maintainer's Apple Development certificate, and installed by
  Sparkle within the hour (ADR 0059). `script/install.sh` (one recipe with CI's,
  `script/lib/installed-build.sh`) stays for an install made on the Mac: the first one, and a
  build of a commit CI has not published.

## Consequences

- A dev catalog starts empty unless seeded; it was seeded once from the existing
  data with an APFS clone.
- Dev scripts still refuse to launch while any process named `Otos` runs,
  including the installed app, because their log predicates match by process name.
- A pending install leaves the previous build installed until it can run.

### Defers

- Data locations and the smoke seam — ADR 0020. Logging levels and facade — ADR 0015.
  Self-update, its signing and its release pipeline — ADR 0059.

## Confirmation

`script/lib/installed-build.sh` (`otos_check_installed_build`), run by `script/install.sh` and
`script/release.sh`, refuses a build whose bundle id is not `net.melisma.Otos`, whose
signature does not verify, or that lacks `get-task-allow`. `script/install.sh` refuses a
dirty tree and a tree that changed during the build, and stops with `phase=pending` while
ADR 0020's busy predicate holds. Review rule: a change to the install recipe that drops `-O`,
the bundle-id suffix or the `OSLogPreferences` profile contradicts this ADR.

## Retirement proof

Retired only if the installed app no longer needs to be debuggable (for example if it ships to
other Macs, which needs Developer ID signing and a Release build), or if Xcode's archive keeps
`get-task-allow`; either needs a superseding ADR beside ADR 0059.

## Reversal plan

Switch the recipe in `script/lib/installed-build.sh` to a Release archive and drop the
`get-task-allow` check, which gives up lldb and Instruments on the installed app. Merging the
two identities would also need the installed catalog moved into the dev folder and the schema
lock-out accepted.
