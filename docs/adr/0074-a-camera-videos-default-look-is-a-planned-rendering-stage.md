# 0074. A camera video's default look is a rendering stage planned once per clip

- Status: superseded by [0076](0076-camera-video-auto-sets-the-sliders.md) (never shipped: the stage was replaced by Auto's slider values before it merged)
- Date: 2026-12-01

## Context and problem

The owner decided (2026-11-30, tracking issue #37) that a camera's neutral HLG and log footage
show a processed look by default, as RAW photos do (ADR 0073): log is converted to HLG
(ADR 0066), then neutral HLG gets a per-clip exposure, strong local contrast and the look at mid
slope 1.3; finished HDR and SDR get nothing. The specification, "round 4 as rendered"
(`docs/research/2026-11-30-default-look-for-camera-hlg.md`, S1–S8), defines every number: the
working space, the curve and chroma, the local contrast gain and its guards, the night-like
test, two exposure rules and the p99 cap. The owner has not yet chosen between the two exposure
rules, bounded lift and scene key. This record decides how the stage is built, where it runs
and how it is switched, so that the choice is one line. Requirements: APP-111, APP-112, and
APP-108–110 as extended.

## Decision drivers

- One picture per clip everywhere: the loupe's player, a poster, the Edit pane, a hand-off and
  an export draw the same frames.
- No flicker: a clip's exposure and strengths do not move from frame to frame.
- Real-time 4K playback through `AVVideoComposition`, with nothing kept between frames.
- The planner reads exactly the gain the frames will get.
- Both rules are built and tested against the specification; turning the look on for video is
  one line, and nothing turns it on before the owner's pick.
- The Settings switch and the Edit pane's checkbox are ADR 0073's, extended, not a second set.

## Considered options

### A plan per clip, read from four frames, applied to every frame (chosen)

- Good: S2–S8 decide once per clip; every frame and every surface applies the same numbers; a
  frame's cost is the look's kernels plus one local contrast pass at most 960 × 540.
- Bad: making the plan decodes four frames and runs the analysis a few dozen times (the S8
  bisections); it is done before the first frame is drawn.
- Failure modes: a clip whose four frames miss its light (a cut to night halfway) is planned for
  the frames read; the plan logs its rendered p5, median and p99 so a wrong one is diagnosable.

### Per-frame adaptation (the plan for each frame)

- Good: follows a clip whose light changes.
- Bad: exposure and strengths move with every frame (flicker); the S8 searches per frame cost
  far more than a frame's budget.

### A plan stored in the catalog

- Good: made once per clip ever, not once per process.
- Bad: a schema and an invalidation rule before a measurement asks for them; the plan is a pure
  function of the file and the rule, so an in-process memo (`CameraRenderingPlans`) keyed by
  path, size, modification date, source and rule is the smallest correct holder.

### The planner on the CPU, apart from the kernels

- Good: no GPU round trips while planning.
- Bad: a second implementation of the tone mapper's analysis, which would disagree with what the
  frames get. The planner reads the gain through the same Metal kernels
  (`LocalContrastAnalysis.deltas`) and applies the guards as S4 and S8 define them.

## Decision

- `CameraRenderingPlanner` reads four frames (10, 35, 60 and 85% of the clip) through Core Image
  as HLG, takes them to the look's scene light (S1), samples them on the tone mapper's grid
  (S2), and makes one `CameraRenderingPlan` by S5–S8: scene class, exposure by the rule, p99
  cap, the β/H/S searches and exposure lowering.
- `CameraRendering.applied` draws a frame with a plan: scene light, `LocalContrast` with the
  camera's setting (K = 16, σ = 1/1.56, an 18-stop domain, the black guard read through the
  curve), then `CameraLook.look` (the curve at the plan's gain, chroma, gamut compression, HLG
  encode). The look's kernels are compiled once per process.
- `CameraExposure` owns both rules and every scene fact they read; `CameraExposure.chosenRule`
  is the owner's pick. While it is nil the default look covers no video: no plan, no
  composition, no release of video renderings, and the Settings and Edit pane labels name RAW
  photos only. Choosing a rule is that one line.
- The look is applied after the source stage's log conversion and before the upright
  transform and every slider, in the one composition (`VideoEditComposition`) the player, a
  poster, the Edit pane's frames and an export use. A video drawn with it is re-encoded on
  export and hand-off, as an edited one is; Original still copies the file.
- Auto on a video drawn with the look fits on frames drawn with it, and skips its own local
  contrast match (`HDRMatch.localContrast`), which the look already draws.
- The switches are ADR 0073's: Settings ▸ General's toggle, named `Show RAW photos and camera
  videos with a default look` once video is covered, and the Edit pane's `Default Look`
  checkbox, shown for a video whose source takes the rendering. Turning the setting over
  releases the renderings of every video not recorded by a phone maker with the RAWs'; v88
  releases them once, for posters drawn before the look.

## Consequences

- A camera clip's first frame in the loupe waits for its plan; a later open of the same clip in
  the same process does not.
- A source override to another camera source draws the clip without the look until the player
  is prepared again; turning the setting over re-prepares the loupe's video.
- The planner reads a texel's region level with one bilinear sample of the region level, not
  S4's upsampling; the difference is not measured.
- v88 and `chosenRule` land together: v88 must not reach users while no rule is chosen, or every
  camera video's poster would be drawn again for nothing.
- Measurements: `docs/research/2026-12-01-camera-rendering-stage.md`.

## Confirmation

`CameraExposureTests` and `CameraLookTests` check S5–S7's numbers and the kernel against a
double-precision rendering of S3; `CameraRenderingTests` checks both rules' plans, the
night-like case, the planner's gain reading, a generated clip's plan, the gating and the
stage's bounded cost; `CatalogStoreSchemaMigrationTests` checks v88 and the release SQL.
