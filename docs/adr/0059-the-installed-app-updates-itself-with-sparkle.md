# 0059. The installed app updates itself with Sparkle

- Status: accepted
- Date: 2026-11-26

## Context and problem

The installed app (ADR 0030) was brought up to date by building `main` on the test Mac.
Work merged from a cloud session, which cannot reach the Mac, reached the installed app only
when something on the Mac built and installed it. The installed app now updates itself with
Sparkle (2026-11-26), signed with its own update key and the maintainer's Apple Development
certificate; Sparkle does not need notarization.

### MECE Decision Scope

This ADR owns how the installed app learns of, fetches, checks and installs a newer build,
and how CI makes and publishes that build. It defers what the installed build is (identity,
Debug at `-O`, symbols, logs) to ADR 0030, the busy predicate to ADR 0020, and the CI jobs that
prove a commit to `.github/workflows/ci.yml`.

## Decision drivers

- Work merged from a cloud session reaches the installed app without anything built on the
  Mac.
- Installing never interrupts work: no update quits Otos in the middle of an import.
- Nothing runs other people's workflows on the test Mac; the repository is public.
- The installed build keeps what ADR 0030 makes it (`get-task-allow`, `#if DEBUG`
  diagnostics).
- No hand-written code for what a maintained dependency does exactly (ADR 0001).

## Considered options

How the installed app gets a newer build:

### Sparkle 2, pinned, updating from builds CI publishes to GitHub Releases (chosen)

- Good: Sparkle does each step, signature checks and the replace-and-relaunch included, and
  is maintained for exactly this; CI builds every `main` commit CI passed that changes the
  app.
- Bad: a third-party dependency; updates need the update key's public half committed and the
  four secrets in the vault.
- Failure modes: a secret the vault does not give fails the release job, which then
  publishes nothing; a build without the public key never starts Sparkle.

### The Mac's own updater: a launchd agent that pulls `main` and builds it

- Good: no dependency and no published builds.
- Bad: it needed the Mac's checkout kept clean and on `main`, built on the Mac for every
  merge, and was replaced before it was set up.
- Failure modes: a dirty or switched checkout stops updates.

### A self-hosted Actions runner on the Mac

- Good: CI's own builds land on the Mac that runs them.
- Bad: the repository is public and takes pull requests from anyone.
- Failure modes: their workflows would run on the test Mac.

### Hand-written update code (download, verify, swap)

- Good: no dependency.
- Bad: Sparkle does each step, signature checks and the replace-and-relaunch included, and
  is maintained for exactly this.
- Failure modes: a hand-written signature check or swap that is wrong.

How builds are signed and built:

### Otos's own update key and the Apple Development certificate, the Debug build at `-O` (chosen)

- Good: these installs and updates need no notarization, and the build keeps
  `get-task-allow` and its diagnostics (ADR 0030).
- Bad: the signer's name and team ID are in every published build's signature.
- Failure modes: none recorded.

### Developer ID signing and notarization

- Good: Gatekeeper's path for apps others download.
- Bad: these installs and updates need neither.
- Failure modes: notarization refuses `get-task-allow`, which ADR 0030 keeps.

### A Release build

- Good: the configuration apps usually ship in.
- Bad: drops `get-task-allow` and `#if DEBUG` diagnostics (ADR 0030).
- Failure modes: the installed build loses what ADR 0030 makes it.

When an update installs:

### When no import or reorganization is in flight (chosen)

- Good: installing never interrupts work.
- Bad: an update waits while work runs.
- Failure modes: none recorded.

### Installing on Sparkle's schedule

- Good: Sparkle's default.
- Bad: Sparkle, not Otos, would decide when Otos quits.
- Failure modes: it would quit Otos in the middle of an import.

How a release is versioned:

### Semantic versions from the published tags, the commit count for Sparkle (chosen)

- Good: the published tags already say which version is newest; a maintainer decides a new
  series by changing `MARKETING_VERSION`.
- Bad: none recorded.
- Failure modes: none recorded.

### A version file bumped by each release

- Good: the version is in the repository.
- Bad: it needs a commit on `main` per release.
- Failure modes: the release would then build that commit again.

### The version from commit messages (feat → minor, fix → patch)

- Good: no one decides the version.
- Bad: it makes every merge's title decide what users see.
- Failure modes: a mistitled merge changes the version users see.

Where the feed is served:

### The latest release's URL (chosen)

- Good: a release already holds the archive; its latest-release URL serves the feed with no
  second place to publish to.
- Bad: none recorded.
- Failure modes: none recorded.

### GitHub Pages for the feed

- Good: a stable site for the feed.
- Bad: a second place to publish to.
- Failure modes: the feed and the release disagree.

## Decision

1. **Sparkle 2, pinned.** Sparkle 2.10.1 (`exactVersion`, resolved by commit in
   `Package.resolved`) is linked into OtosKit, where the app's code lives, and embedded by
   the app. A newer Sparkle is taken by a deliberate bump.
2. **Signed by Otos's own update key and the maintainer's Apple Development certificate; not
   notarized.** Sparkle accepts an update only when its archive's EdDSA signature matches
   the public key the installed app carries (`SUPublicEDKey`, the build setting
   `OTOS_SPARKLE_PUBLIC_ED_KEY`) and its code signature matches the installed app's. The key
   is Otos's alone: it lives in the login keychain under the account `net.melisma.Otos`, not
   `generate_keys`'s default account, which every app signed that way would share. CI
   signs with the same Apple Development certificate the Mac's own installs use: the team's
   newest one that Apple's revocation service (OCSP) accepts, because a revoked one still
   reads as valid in a keychain; the release asks the same service to explain a refusal. An update
   keeps the app's privacy permissions and Keychain items, and the build keeps
   `get-task-allow` (ADR 0030): lldb and Instruments still attach.
3. **Only the installed app updates.** `AppUpdater` starts Sparkle only for the product
   identity `net.melisma.Otos`, carrying the update key, outside a test host. A dev build
   would replace itself with another identity's build; a build without the key could not
   check a download.
4. **Hourly, silent, in the background.** Sparkle reads the feed every hour
   (`SUScheduledCheckInterval` 3600, its shortest), and downloads a newer build without asking
   (`SUAutomaticallyUpdate`). App ▸ Check for Updates… asks at once and shows what it finds;
   only a build that updates itself offers it. It never does nothing when chosen: Sparkle
   answers a check with nothing while a session of its own is in progress
   (`SPUUpdater.checkForUpdates` returns at `sessionInProgress`, Sparkle 2.10.1), and its
   session stays open for as long as Otos holds a downloaded update (decision 5). So while Otos
   holds one, the item says which version waits and why (`Otos 1.0.9 Is Ready to Install`:
   it installs when the import, export, eject or library reorganization in progress finishes, or at once if
   the user quits); while Sparkle's own check or download runs, the item is disabled, following
   Sparkle's `canCheckForUpdates`, so choosing it never appears to do nothing.
5. **Installing never interrupts work.** Sparkle hands the downloaded update's install to
   `UpdateInstallGate`, which holds it while an import, a reorganization, an eject or an
   export is in flight and runs it once none is: Sparkle quits Otos, replaces it and opens it
   again. These are the jobs a relaunch does not finish as the user asked; Move to Trash and
   RAW versions resume by themselves and hold nothing. `OperationalWork` keeps which are in
   flight, each reported by its one owner from the user's request to its outcome, so the gate
   waits on facts, never on time (ADR 0033), and asks again as the install runs. The catalog's
   journals are one of the reports, not the answer: they hold one row per file or component,
   for crash recovery, and are empty between two files and after the last one, while the run
   still verifies, erases and ejects the card. On 2027-01-01 a gate that read only the
   journals restarted Otos in that moment: the import looked crashed and its card was never
   ejected. The install runs from the main run loop's
   own callback, never inside a main-queue job, because quitting can wait on a reply that
   arrives as one. A quit before then installs the update as Otos quits, Sparkle's default.
6. **CI builds and publishes every `main` commit CI passed that changes the app.**
   `.github/workflows/release.yml` runs after CI, only for a push to `main` that passed, in the
   environment `release`. Its first step fetches the certificate, its password, the team ID and
   the update key from an Azure Key Vault with no stored credential: the job's
   GitHub OIDC token signs in as the Entra app `gh-otos-release`, which trusts only
   `repo:tonimelisma/Otos:environment:release` and reads only those four secrets.
   `script/release.sh` publishes only when something under `Otos/`, `OtosKit/`,
   `Otos.xcodeproj/` or `Config/` changed since the newest release (a new versioning scheme
   alone is no reason for a release); a commit of docs or scripts
   alone ships nothing. It builds by the recipe `script/install.sh` uses
   (`script/lib/installed-build.sh`) with the certificate imported into a keychain of the run's
   own, signs the zipped app with the update key (on standard input), and publishes the release
   `v<x.y.z>` with the archive, its dSYMs, the feed (`script/appcast.sh`) and a disk image for
   installing by hand (`Otos.dmg`, signed with the app's certificate: the app beside a link to
   Applications; the release notes say how to open an app that is not
   notarized). It is marked latest, so `releases/latest/download/appcast.xml` and
   `…/Otos.dmg` always name the newest build. A commit no newer than the newest release is
   skipped; the newest three releases are kept.
7. **No updater with known advisories ships.** Before it builds, the release asks the OSV
   database about the Sparkle version `Package.resolved` pins (`script/sparkle-advisories.sh`)
   and stops on any advisory, or when OSV does not answer. A fix is a deliberate Sparkle bump.
8. **Semantic versions for people, the commit count for Sparkle.** Each release is the next
   patch of the project's `MARKETING_VERSION` series, `x.y` (semantic versions, bumped on every
   release, 2026-11-26): `script/release-version.sh` takes the newest published
   `v<x.y.z>` and adds one to its patch, or starts a newer series at `x.y.0`, and the build
   carries it as `CFBundleShortVersionString`. A new major or minor version is a commit that
   changes `MARKETING_VERSION`, a maintainer's decision. Sparkle compares `CFBundleVersion`, the
   commit count: `main` takes only squash merges, so it grows with every merge, and builds
   published before semantic versions (`build-1598`, `build-1599`) compare below every later
   one. The version is taken from the published releases, not committed to a file, so a release
   never needs a commit of its own.

9. **A release launches what it ships.** Before publishing, `script/release.sh` unpacks the
   zipped app it is about to publish and runs `script/app-capture.sh` on it: the seal must
   verify (`codesign --verify --deep --strict`), and the app, in a sandbox home with a
   library of generated media, must report its first grid (`op=launch.firstGrid`) and draw
   its window, light and dark. A build that does not publishes nothing (`op=release
   phase=failed reason=launchCheck`), and the installed app keeps the build it has. The
   captures are kept as the run's artifact `release-captures-<run>` (ADR 0061).

## Consequences

- Updates need the update key's public half committed as `OTOS_SPARKLE_PUBLIC_ED_KEY` and the
  four secrets in the vault. The first install is the first release's disk image, dragged to
  Applications once. A secret the vault does not give fails the release job, which then
  publishes nothing, and a build without the public key never starts Sparkle.
- A build installed from the Mac (`script/install.sh`) is updated by the next published build
  with a higher commit count.
- An update quits and reopens Otos when no import or reorganization is in flight, as an
  install from the Mac did.
- The signer's name and team ID are in every published build's signature.

### Defers

- What the installed build is, its symbols and logs — ADR 0030. The busy predicate — ADR 0020.

## Confirmation

- APP-097 (the installed app updates itself) is validated by
  `OtosTests/AppUpdatesTests.swift`.
- `script/release-test.sh` (run by `script/check.sh` and CI's `ci.yml`) holds the feed
  `script/appcast.sh` writes, the inputs it refuses, the version `script/release-version.sh`
  gives, and that the advisory check asks about the pinned Sparkle.
- `script/sparkle-advisories.sh` fails the release when the pinned Sparkle has known
  advisories; `script/release.sh`'s launch check publishes nothing for a build that does not
  report its first grid (`op=release phase=failed reason=launchCheck`).

## Retirement proof

Retired only by a superseding ADR that shows a better path for the installed build (for
example the App Store or a platform updater that keeps ADR 0030's build), or that Sparkle is
no longer maintained or carries an advisory with no fixed version.

## Reversal plan

Remove the Sparkle package and `AppUpdater`, the release workflow `.github/workflows/release.yml`
and `script/release.sh`, `script/appcast.sh`, `script/release-version.sh` and
`script/sparkle-advisories.sh`; the installed app is then built on the Mac
(`script/install.sh`). Retire APP-097. Installed builds stop updating until reinstalled.
