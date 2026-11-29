# 0045. Auto crop and Auto straighten use two converted models

- Status: accepted; supersedes the Vision horizon and saliency parts of
  [ADR 0036](0036-edit-recipes.md)
- Date: 2026-11-02

## Context and problem

The edit panel's Crop section offers one-click straightening and cropping. The first versions
used Apple's Vision framework: the horizon detector for straightening, and saliency boxes placed
by hand-made rules ("Subject", "Thirds") for cropping. Neither held up when measured
(`docs/research/2026-11-01-auto-straighten-and-crop-suggestions.md`):

- **Vision's horizon** reports confidence 1.0 on every answer. Against calibrated iPhone gravity
  on 114 of the reference library's photos, it was off by more than 5° on 22 of the 59 it answered, and
  nothing distinguishes those answers from its good ones.
- **The hand-made crops** were the weakest class in the literature. The rule of thirds alone
  barely predicts aesthetic ratings (Amirshahi et al. 2014), and saliency-only cropping was
  withdrawn by Twitter after bias findings (Yee et al. 2021).

The camera's own gravity reading (MediaMetadata `levelingTurnDegrees`, ADR 0036) is right but
exists only for iPhone back-camera photos.

## Decision drivers

- Never knowingly wrong: a suggestion that cannot tell its wrong answers from its right ones
  is not offered.
- Measured against a reference (calibrated gravity, GAICD, a blind A/B), not assumed.
- Runs on the Mac, on the CPU, fast enough to read when a photo opens.
- Licences that allow shipping converted weights, and weights under GitHub's 100 MB limit.

## Considered options

The options answer four questions; the chosen answer leads each group.

How to straighten:

### Gravity, else GeoCalib when confident, else unavailable (chosen)

- Good: of the photos GeoCalib reads, 93% are within 2° of the gravity reading and none is off
  by more than 5°.
- Bad: about 40% of photos without gravity get no Auto straighten.
- Failure modes: a photo with no confident reading shows the button unavailable, with a
  tooltip saying so (DES-038).

### One Auto that falls back to Vision's horizon

- Good: an answer for more photos.
- Bad: a fallback that cannot tell its wrong answers from its right ones presents a made-up
  fix as a correction.
- Failure modes: Vision's horizon was off by more than 5° on 22 of the 59 photos it answered,
  each reported at confidence 1.0.

How to crop:

### FocalNet's human-preference crop ranker (chosen)

- Good: identical to its ONNX reference on GAICD's 500 test photos; about 0.1 s per photo; its
  crops were rated good in a blind A/B.
- Bad: 18 MB of weights at full precision.
- Failure modes: a frame it keeps whole leaves the button unavailable.

### FrameLite (Apache-2.0, vision-language model)

- Good: it had the best benchmark scores (FCDB IoU 0.717 against FocalNet's 0.656 and 0.643
  uncropped).
- Bad: it needs about 2 GB of weights and 8 s per photo here, which rules it out.
- Failure modes: a read too slow to finish when a photo opens.

### GAIC (MIT)

- Good: an older ranker for the same job.
- Bad: its custom region-pooling operations do not convert to Core ML. FocalNet does the same
  job at 19 MB.
- Failure modes: it cannot run in Core ML at all.

### ProCrop

- Good: none the ADR records beyond being another crop model.
- Bad: non-commercial, no-derivatives licence, and its code and weights are unreleased.
- Failure modes: it cannot be shipped.

### The Human-Centric Cropping model

- Good: none the ADR records beyond being another crop model.
- Bad: it declares no licence at all.
- Failure modes: it cannot be shipped.

### The hand-made Subject and Thirds crops from Vision's saliency

- Good: no model to ship.
- Bad: the weakest class in the literature (Amirshahi et al. 2014; Yee et al. 2021).
- Failure modes: crops that barely predict what people prefer.

Where the models run:

### Core ML on the CPU (chosen)

- Good: the CPU reads the same values at about the same speed and leaves the GPU to the live
  render.
- Bad: CPU time during a read, 0.2–2 s each.
- Failure modes: queued readings of closed windows; a reading cancelled while it waits never
  starts.

### The GPU or the Neural Engine

- Good: hardware made for the models.
- Bad: on the GPU, eight concurrent predictions deadlocked inside MPSGraph, every thread parked
  on its lock; parallel test runs reach that. The Neural Engine refuses a function name on a
  multi-function model.
- Failure modes: a deadlocked read; a GeoCalib function that does not load.

### Core AI

- Good: Apple's newer model framework.
- Bad: the macOS 27.2 SDK's `CoreAI` module has no public interface yet.
- Failure modes: none, since it cannot be used.

Where readings live:

### Read again when the photo is next edited (chosen)

- Good: no schema, and nothing to go stale.
- Bad: each opening reads again (0.1 s crop, about 0.35 s level).
- Failure modes: none beyond the read's cost.

### Storing the readings in the catalog

- Good: no read when the photo opens again.
- Bad: nothing else reads them, and both are cheap to read again when the photo is next
  edited.
- Failure modes: a stored reading that outlives an edit to the photo.

## Decision

**Auto straighten** (Level ▸ Auto):
- **Sources, in order:**
  - The camera's gravity reading, when the photo has one.
  - Otherwise GeoCalib's roll (Veicht et al., ECCV 2024), but only when its own uncertainty is
    at most 3°.
- **Unavailable** when neither applies.
- **Turns and flips:** the reading levels the upright, unflipped photo, which a quarter turn
  keeps level; each flip reverses it.

**Auto crop** (Suggested ▸ Crop):
- **Model:** Appwrite FocalNet's human-preference crop ranker, choosing by its own rule among ten
  shapes, so the crop takes whatever shape suits the photo.
- **Unavailable** when FocalNet keeps the frame whole (overlap with the whole frame 0.97 or more).
- **Per frame:** it is read for the frame as saved, and re-read when a turn, flip or straighten
  changes that frame.

**When and where they run:**
- **Timing:** both are read when the photo opens in the panel, so a button is available only once
  there is something to apply, and its tooltip says when there is not (DES-038).
- **Lane:** one newest-wins analysis lane owns the reads (`editAnalysisStream`).
  The reads develop only the photo the renderer has open. A read for a photo the user has
  already left develops nothing, because reopening a RAW costs about a second and pushes out the
  photo being edited.
- **Engine:** both models run through Core ML on the CPU, owned by one `EditAnalyzer` per window
  that loads them on first use. Its readings run one at a time on its own queue. A prediction
  cannot be interrupted once it starts, so a reading whose caller was cancelled while it waited
  (the lane ended with its window) is never started: it throws `CancellationError` when its turn
  comes, and the lane publishes nothing after it is cancelled. Otherwise every closed window's
  readings would still run, each 0.2–2 s, ahead of the readings someone is waiting for.
- **Debug speed:** the installed app is a Debug build (ADR 0030), so the per-pixel Swift around
  the models is written for an unoptimized compiler. That means scalar loops over unsafe buffers,
  a summed-area table for crop retention, and model outputs read from memory. On four photos this
  cut the reads from about 1 s (crop) and 4 s (level) to 0.16 s and 0.5–0.65 s, with identical
  results.
- **Loading:** Core ML specializes a model for the Mac on its first load and caches the result.
  - FocalNet: 0.2 s the first time, then 8 ms.
  - GeoCalib: each shape function loads the first time a photo of that shape is read, about
    1.8 s and 58 MB of cache cold on an M1 Pro, then 7 ms. Loading all nine shapes up front cost
    15 s and 525 MB for shapes most libraries never use.

**The models ship converted, in the repository:**
- **`FocalNet.mlpackage`**, 18 MB, at full precision:
  - Converted from FocalNet's own PyTorch checkpoint.
  - Identical to its ONNX reference on GAICD's 500 test photos: rank correlation 0.7646, the same
    top crop on all 500.
  - Half precision changed the top crop on 3.6% of photos, so it was not used.
- **`GeoCalib.mlpackage`**, 61 MB, at half precision:
  - The network only, with one function per input shape, since Core ML cannot size its upsampling
    from a flexible shape. The functions share one copy of the weights.
  - The random starting bases of its NMF block are fixed to one seeded tensor, so a photo always
    reads the same.
  - Neither half precision nor the fixed bases changed accuracy on the reference library's 114 photos, and
    half precision keeps the weight file under GitHub's 100 MB limit.
- **GeoCalib's solver** is ported to Swift (`PerspectiveFieldSolver`). It matches GeoCalib's own
  solver to a median 0.0006° of roll on all 114 photos, with the same step count on every one and
  the same confident-or-not decision on every one.

**Measured on this Mac (M1 Pro, CPU):**
- **Auto straighten:** 61% of the 114 photos get a GeoCalib reading; of those, 93% are within 2°
  of the gravity reading and none is off by more than 5°. About 0.35 s per photo.
- **Auto crop:** FocalNet crops about 15% of photos (45 of 300). Where it does, Swift and Python
  choose the same crop (44 of 44); the two disagree about cropping at all on 6 of 300, borderline
  photos where resizing differs. About 0.1 s per photo. Its crops were rated good in a blind
  A/B.

**Licences and attribution:**
- FocalNet: MIT.
- GeoCalib: code Apache-2.0; weights CC-BY-4.0, © 2024 ETH Zurich. Converting the weights is a
  modification under that licence and is stated.
- The licence texts and the attribution ship in the framework (`OtosKit/Resources/Licenses`).

## Consequences

- **App size:** the app grows by about 79 MB of models.
- **Repository:** the two packages are binary files; a model change is a new conversion,
  recorded in the research note.
- **Coverage:** Auto straighten covers more photos (gravity, plus confident GeoCalib) and is
  never knowingly wrong; about 40% of photos without gravity get no Auto straighten, which is
  the honest answer.
- **Removed:** the Subject and Thirds suggestions and the Vision horizon.

## Confirmation

- `OtosTests/AutoEditModelTests.swift` (`Validates: APP-048`) holds the Swift solver, the
  confident-or-not rule, the converted shapes, the crop candidates and their choice, and that
  the bundled models read a photo the same way every time.
- `OtosTests/EditAnalyzerTests.swift` holds that a reading cancelled while it waits its turn
  never runs.
- The requirements under APP-048 in `docs/requirements.md` (`Level ▸ Auto`, `Suggested ▸ Crop`)
  name ADR 0045, and `script/process-check` keeps their `Validates` tags in step.
- Review rule: a new suggestion source or compute unit for these models supersedes this ADR,
  with its measurement.

## Retirement proof

A model or framework measured on the same references that reads more photos without being
knowingly wrong (against calibrated gravity) or crops as well (GAICD, a blind A/B), at a cost
that can run when a photo opens, with a licence that allows shipping it.

## Reversal plan

Remove `FocalNet.mlpackage` and `GeoCalib.mlpackage`, `PerspectiveFieldSolver` and
`EditAnalyzer`, and the `Level ▸ Auto` and `Suggested ▸ Crop` requirements; the app shrinks by
about 79 MB. An applied suggestion is saved as the recipe's ordinary crop and straighten
values (`Auto Straighten` and `Auto Crop` are undo step names), so no catalog migration is
needed.
