# Edit panel

GOVERNS: `OtosKit/Views/EditPanelView.swift`, `OtosKit/Views/EditHistogramView.swift`, `OtosKit/Views/CropEditorView.swift`, `OtosKit/Views/VideoSourcePresentation.swift`

The trailing inspector where one photo or video is edited (DES-092, ADR 0036, ADR 0065).
It is how the user changes what a photo or video looks like everywhere in Otos, without
changing the original.

## L1 primary fact

Which photo the controls will change: its file name, or `No Selection` when there is no
single photo to edit.

## Placement and collapse

A SwiftUI `.inspector` on the content pane: a full-height trailing column that
collapses and expands the way the sidebar does, with a draggable width (240–360 pt,
280 by default). Three ways to show or hide it, all calling one intent:
- the toolbar's Edit button (`slider.horizontal.3`, tooltip `Show Edit` / `Hide Edit`);
- View ▸ Show Edit / Hide Edit, named for the panel without the word "panel", as Panels
  asks;
- E, Lightroom desktop's key for Edit (DES-093).

It is shown in every view mode. It edits the current target (the grid's selection, the
loupe's photo, compare's active pane) when that is exactly one image, RAW or video. A
video's edit is drawn by the loupe's player as it plays or stands paused (ADR 0065); the
histogram, the white balance picker and the crop tool read the frame the player shows. The loupe
and compare panes follow a drag live; a grid tile updates when the drag ends.

## Levels

| String | Level |
| --- | --- |
| File name / `No Selection` | L1 (`title2`, semibold, middle-truncated) |
| Histogram | a picture, no text (DES-100) |
| `Auto`, `Revert to Original`, the Show Original toggle's tooltip | L2 (`body`, small control) |
| A video's `Source` and its pop-up's title (`Sony S-Log3 / S-Gamut3.Cine`, `Neutral HLG`) | L2 (`body`; the pop-up a small control, DES-051) |
| A RAW temperature's scale labels (`2500`, `4000`, `10000`) | L3 (`footnote`, secondary) |
| Section heading (`Crop`, `Light`, `Curve`, `Color`) | `.title3`, regular, beside the section's symbol |
| Control name, control value field, `Reset`, `Crop` / `Done`, `White Balance`, `Level` and its `Auto`, `Suggested` and its `Crop`, `Rotate & Flip`, `Aspect` and its titles | L2 (`body`); values `.monospacedDigit()` (DES-005) |
| A control's name and value while it is at its neutral value | L2 in secondary color |

Four sizes, two weights (DES-004's edit panel deviation): the file name, the section
headings, the controls, and a RAW temperature's scale labels. Photos' section titles are
larger than its controls' names, so a section reads before its controls; the file name
above them stays the largest.

## Zones and height

A header zone, then one zone per section in Lightroom desktop's order, laid out as Photos
lays out its Adjust list. The header is the file name, the histogram (64 pt, DES-100) and a
row with the Show Original toggle (`square.split.2x1`, drawn pressed while on, DES-097's
idiom) and `Auto` (a small push button; for a RAW, one with a menu) on the left and `Revert to Original` on the right, 8 pt
apart. A video's header ends with its Source line (below).

A hairline sits above each section, so where one ends and the next begins reads without
counting whitespace. Each section is a heading row over its controls: the disclosure
triangle, the section's symbol (`crop`, `sun.max`,
`point.topleft.down.to.point.bottomright.curvepath`, `paintpalette`, `swatchpalette`, `circle.dashed`,
`triangle.lefthalf.filled`, `camera.aperture`, `camera.filters`) and its title on the left; on the right a quiet
borderless `Reset`, so the headings do not read as a column of push buttons. A section with changes
says so (DES-122): a checkmark in the accent right after its title, and its `Reset` in primary
text; a section without changes has no checkmark and its `Reset` is tertiary. The checkmark
turns the section's changes off in the loupe to compare, as Photos' adjustment checkmarks do:
it becomes an empty circle, nothing is saved, and any change to the edit or another photo
turns every section back on.
The controls are indented 16 pt under the heading, which puts them under its symbol.

Crop's rows stand in three groups 12 pt apart (rows are 4 pt apart), so the section reads as
one tool with three jobs and not as a list:
- **straightening:** Straighten and Level;
- **turning:** Rotate & Flip;
- **framing:** Aspect and Suggested.

The row labels name the groups, with no sub-headings. This follows Lightroom Classic's Crop &
Straighten panel, one tool with labelled groups, rather than splitting straighten into a
section of its own. Straightening rescales the crop, so the two are one geometry.

Each control is drawn as Lightroom draws it: its name and value on one line, label left
and value right (DES-017), over a small slider at the section's width. A slider's filled
track is the neutral secondary color, not the accent: a slider is a value, not a selection
(DES-024), and most sliders here are neutral at their middle, where a fill from the left
edge would read as an amount. A control at its neutral value draws its name and value in
secondary color, as Lightroom dims an untouched slider, so what was changed stands out.

Spacing is 16 pt padding, 12 pt on either side of a section's hairline, 8 pt between a
heading and its controls, and 4 pt between controls (DES-050).

Sections, in order (Lightroom desktop's order, ADR 0036; Calibration, which only Lightroom Classic has, last as there):

| Section | Controls |
| --- | --- |
| Trim (a video only) | `Start` and `End` of the trimmed range (`0:07.4`, minutes, seconds and tenths; `Beginning` and `End` while untrimmed), and `Trim…`, which shows the player's trim UI (Photo ▸ Trim Video…, ⌘T); Reset clears the trim |
| Crop (a tool above the sections) | `Crop` / `Done` (Return while on); Straighten (−45.0…+45.0°, 0.1° steps, positive clockwise); `Level`: `Auto` (a small push button) and the straighten line's ruler (`ruler`, a toggle drawn pressed while armed); `Rotate & Flip`: Rotate Left, Rotate Right, Flip Horizontal, Flip Vertical (borderless icons, as Lightroom's); `Aspect`: its menu (Original, Custom, 1 × 1, 4 × 5, 5 × 7, 2 × 3, 4 × 3, 16 × 9) and Rotate Aspect; `Suggested`: `Crop` (a small push button) |
| Light | Exposure (−5.00…+5.00 stops, Lightroom's range, 0.05 steps; ADR 0077), Contrast (−100…+100), Highlights (−100…+100), Shadows (−100…+100), Brightness (−100…+100), Black Point (0…100) |
| Curve | `Black`, `4%`, `10%`, `20%`, `35%`, `50%`, `70%`, `85%`, `95%`, `White`: how far each tone is lifted or lowered (−100…+100, 100 a quarter of the range) |
| Color | White Balance picker; Warmth (a RAW: 2000–50000 K, even in mireds, 50 K steps, shown `5600 K`; another still: −100…+100), Tint (a RAW: −150…+150; another still: −100…+100), Vibrance (−100…+100), Saturation (−100…+100) |
| Color Mixer | A row of dots, `All` then Red, Orange, Yellow, Green, Aqua, Blue, Purple, Magenta; under it the chosen one's sliders: Saturation and Vibrance for all, Hue, Saturation and Luminance for one (−100…+100) |
| Effects | Vignette (−100…+100, negative darkens), Midpoint (0…100), Feather (0…100) |
| Detail | Sharpness (0…100), Noise Reduction (0…100); for a RAW whose decoder offers them, Color Noise, Detail, Moiré (0…100). A RAW's value starts at its decoder's own amount |
| Optics | Lens Correction (a checkbox), for a RAW with a lens profile only |
| Calibration | Red, Green and Blue, each Hue and Saturation (−100…+100) |

Control names are Apple's iPhone Photos names where Photos has the control (Warmth,
Sharpness, Brightness, Black Point), so a person who edits on an iPhone finds the same words; the rest keep
Lightroom's (issue #7). A video is turned, flipped and cropped but never straightened:
Straighten, Level and Suggested are a still's rows, as Detail's RAW controls are a RAW's.

The panel's controls never appear or disappear between states (DES-053). With no photo
to edit, every control and `Reset` stays in place, disabled, with the tooltip
`Select one photo or video to edit` (DES-038). While the photo is being opened, the tooltip is
`Preparing to edit`. When its original is cloud-only, opening downloads it: the tooltip is
`Downloading the original`, and the histogram's well says the same over the download's bar and
what is left of it (DES-100, DES-086). When its original can't be read (a volume
gone, a file a sync client is replacing), the tooltip is `Can’t read the original right
now`, and the histogram's well says the same in L3 secondary, centered, at its fixed height
(DES-100), so the pane never sits waiting without a word. The photo opens again by itself
when its file or library changes, or when it is selected or shown again. `Reset` is also disabled while its section
is already neutral. Values show their sign (`+0.50`, `-20`); neutral reads `0.00` / `0`. A
RAW's temperature reads in kelvin; as shot, it reads the camera's value.

The Color section's first row is `White Balance` with the picker button at its trailing
edge: `eyedropper` at rest, `eyedropper.full` while armed, never color alone (DES-029). It
is enabled only in the loupe, with the tooltip `Open the photo in the loupe to pick a neutral
point` elsewhere.

The Color Mixer shows one color's sliders at a time, as Lightroom desktop's does. The chosen dot is
ringed and its name stands at the row's start, so it is never told by color alone (DES-029). Stepping
through the adjustments with , and . chooses the dot of the slider it reaches. An undo step names
the color with the slider (`Undo Blue Saturation`, `Undo Curve Black`).

## Sections fold

Each section heading is a disclosure triangle with the section's name: pointing in from
the leading edge while folded, down while open (Disclosure controls). Sections start open.
Which ones a person folds is remembered across launches. A folded section keeps its Reset
in the heading. The crop tool's section stays open while the tool is on; its heading keeps
its full contrast then, because the section in use must not read as unavailable. Folding
fades the
section's controls in or out (0.25 s, 0.15 s under Reduce Motion; DES-070, DES-075).

## Values can be typed

Each control's value is a field that reads like the value. Clicking or tabbing into it
lets the exact number be typed, with a sign, a degree mark or a kelvin unit as shown.
Return or leaving the field saves it as one step, named for the control. An out-of-range
number clamps, text that is not a number is put back, and Escape puts back the shown value.
While a field is being edited, Edit ▸ Cut, Copy, Paste and Select All act on its text,
as they do in every field (DES-093).

## Crop tool

`Crop` in the panel, Photo ▸ Crop and C turn it on. If needed they first show the panel
and switch to the loupe, as Lightroom desktop does. The loupe then shows the whole frame
(the photo with every edit but its crop), fitted inside a 20 pt inset, with the crop over
it:
- outside the crop, a scrim of black at 55%, the same scrim as the tile badges
  (DES-062);
- the crop's edge as a white 1 pt line, with a rule-of-thirds grid at 45% white;
- eight handles, L-shaped at the corners and bars on the edges, white over a dark
  outline so they read on any photo, each with a 28 pt hit area (DES-051);
- a frame-resize pointer over each handle, and a grab pointer inside the crop; closing the
  tool, by key or button, gives the arrow back at once, wherever the pointer is.

The Aspect menu sits on its own row after an `Aspect` label, so its options read without
opening it (Pop-up buttons).

Dragging inside moves the crop. A corner handle resizes about the opposite corner, and an
edge handle about the opposite edge, staying centered across it. Under a constrained
aspect the crop keeps its shape and shrinks to stay in the frame. With Custom, Shift
during a handle drag keeps the shape the crop had when the drag began (Keyboards).

While the tool is on, the canvas holds the keyboard; its handles show it, with no ring around the canvas (DES-081). The
arrow keys move the crop one pixel of the frame, ten with Shift, and a held key saves as
one step on release. Escape ends the tool. When it ends, the keyboard goes back to where
it was, usually the filmstrip. Choosing an aspect
fits the largest crop of that shape around the current crop's center. Rotate Aspect turns
the shape. The Aspect menu and Rotate Aspect are enabled only while the tool is on.

`Done`, Return, C, Escape, leaving the loupe, another photo, or hiding the panel ends the
tool. The loupe then shows the cropped photo. Rotate Left (⌘[), Rotate Right (⌘]), Flip
Horizontal and Flip Vertical (Photo menu, and the panel's buttons) work with the tool on
or off; Straighten too.

`Level ▸ Auto` straightens the photo by its level reading, as one `Auto Straighten` step: the
camera's gravity reading when the file has one, else GeoCalib's reading of the pixels when it is
confident (ADR 0045). It is available only once the photo has been read and a level is trusted.
Its tooltip says which reading it uses, `Reading the photo’s level` while it reads, and
`No reliable level for this photo` when nothing is trusted, so a wrong tilt is never offered as a
fix. The ruler is the other way.

The straighten line is Lightroom Classic's Angle tool. ⌘-drag anywhere on the photo with the
tool on, or drag after arming the ruler (which turns the tool on), draws a line, white over a dark
outline like the handles, under a crosshair pointer. Letting go turns the photo so that line
is level, or plumb when it was drawn nearer vertical than horizontal, as one `Straighten`
step, and disarms the ruler. A drag shorter than 8 pt is a click and draws nothing.

`Suggested ▸ Crop` applies the crop FocalNet suggests for the frame as saved, in whatever shape
suits the photo, as one `Auto Crop` step (ADR 0045). The frame is read when the photo opens and
again when a turn, flip or straighten changes it. The button is available only once that frame
has been read and FocalNet suggests a crop. Its tooltip says `Reading the photo for a crop`
while it reads and `No crop to suggest for this photo` when FocalNet keeps the photo whole,
which is most photos. Neither Photos nor Lightroom suggests crops, so the row follows the
panel's own idiom: a label, then its act. It works with the crop tool on or off.

## A video's Source line

Before anything renders a video, Otos decides what its recording is (the source stage, ADR
0071): a camera's log encoding, which it converts to HDR by its maker's published transform
(ADR 0066); a camera's neutral HLG, which a look will render; HDR its device already finished
for display; or SDR. A video's header ends with one line naming that decision: `Source` on the
left, and on the right a pop-up button (DES-054: a mutually exclusive choice, with its
introductory label; label left, control right, 7 pt apart, DES-017) titled with the source in
use — `Sony S-Log3 / S-Gamut3.Cine`, `Apple Log`, `Neutral HLG`, `Finished` or `SDR`. Its
menu, in sections:

- **Automatic**: one item naming what was detected (`Automatic` until the file is read), the
  default and the recipe's absence of an override;
- one section per maker — Sony, Canon, Panasonic, Fujifilm, Nikon, DJI, Apple — each log
  encoding named as its maker names it (`Canon Log 3 / Cinema Gamut`, `Apple Log 2`,
  `Fujifilm F-Log2 C`);
- **Neutral HLG**: the recording as it is, a camera's HLG for the look to render;
- **Finished**: HDR its device finished, which Auto leaves alone.

What is detected (APP-106): a log encoding the file records; otherwise SDR unless the clip is
HLG or PQ; HDR carrying Dolby Vision, PQ, or HDR from a phone maker (Apple, Google, Samsung
and the other makers of phones and no cameras) is Finished; any other HLG is Neutral HLG.
There is no SDR override: SDR is what a clip is when it is none of the others.

The menu is for the clip whose camera records nothing (only Apple and Sony record log) or
records it wrong, and for HDR read the wrong way: a phone maker Otos does not know is read as
Neutral HLG, a camera clip someone already graded can be marked Finished. Final Cut Pro's Camera
LUT, Premiere's Override Media Color Space and Resolve's per-clip input colour space sit in
the same place, outside the grading controls. An override is saved as one step (`Undo
Source`), is not an edit of the pixels (an export with no other edit is still the original),
and is kept by Show Original, which shows the clip without its edit but still read as
chosen. Revert to Original removes it with the rest of the edit. The line is a video's only,
as Trim is; a still has no Source line. It is disabled with the other controls, with their
tooltip, while there is nothing to edit; at rest its tooltip is `What the recording is: log is
converted to HDR, and Auto keeps a finished video's tones`.

## Auto

`Auto` (the header's button, Photo ▸ Auto, ⇧A — Lightroom desktop's Auto Tone key) sets every
adjustment but straighten and crop from the picture, as one `Auto` step (ADR 0068), for a photo,
a RAW or a video alike: iPhone Photos' and Lightroom's Auto, in one place. It starts from the
photo's turn, flip, straighten, crop and trim with no other adjustment, so pressing it twice
gives the same picture, and Detail, Effects and Optics go back to their defaults. The sliders
then show what Auto chose, and moving one starts from there. A video whose source is Finished —
HDR carrying Dolby Vision, as every iPhone HDR clip does, or marked Finished in the Source
line — keeps its look: Auto leaves its adjustments at none. A camera's HDR clip, and log footage
(drawn as HLG), gets the camera look the owner chose in rounds 1–5 as slider values (ADR 0076):
Exposure from the clip's planned exposure, Highlights and Shadows from its planned local contrast,
and Contrast (about +60, the look's mid slope), Brightness, Black Point, Vibrance and Saturation
fitted to the look; one marked Neutral HLG gets it whatever it carries. Auto is the one way a
photo or clip gets a look: nothing is drawn under the sliders (ADR 0075).

### Normal and Vivid

A RAW has two Autos (ADR 0088). Its `Auto` button carries a menu, `Normal` and `Vivid`, with a
checkmark on the one the sliders came from; a click on `Auto` itself, Photo ▸ Auto and ⇧A use the
one Settings names. Photo ▸ `Normal Auto` and `Vivid Auto` are the menu bar's way to each. Normal is
the Auto above. Vivid sets Curve, Color Mixer and Calibration to the look of Sony's Vivid picture,
the same for every RAW, at once and without reading the photo. The checkmark stays when a slider is
moved afterwards and goes with Revert to Original. Any other photo, and a video, has one Auto and no
menu.

Settings ▸ RAW Photos ▸ `Look for unedited photos` (below) names it; with `None`, the button uses
Normal.

### Auto applied by default

Two settings, one for each kind, are Lightroom Classic's Raw Defaults with Auto Settings (ADR 0075,
ADR 0076, ADR 0090): Settings ▸ RAW Photos ▸ `Look for unedited photos` (a pop-up of `None`, `Normal
Auto` and `Vivid Auto`, Normal until changed; tooltip `Normal reads each photo; Vivid gives every
RAW photo a camera’s vivid contrast and color`) and Settings ▸ General ▸ `Apply Auto to camera HDR
and log videos` (on by default; tooltip `Set the sliders of each unedited camera HDR or log video
with Auto`). Otos applies the same Auto, in the background, to every RAW and every camera HDR or log
clip nobody has edited, so its sliders show Auto's values the first time the panel opens it, and the
grid, the loupe, an export and a conversion draw them. A phone's HDR and an SDR clip are left as
they are. A thumbnail stays as it is until the item drawn with Auto replaces it. If the panel
already shows the item when Auto lands, and holds no change of its own, it takes Auto's values.
Revert to Original is the per-photo off: the sliders go back to zero and Auto is never applied to
that photo again. Choosing None, the other Auto or the switch off takes Auto back from every item of
that kind it applied to that nobody has changed since; a photo anyone edited keeps its edit. Auto
applied by default is not an edit of the person's: such a photo carries no edited mark (DES-099)
until someone changes it.

It is read on the edit lane, after any edit still being saved: a second or so for a RAW or a
video. While it reads, the button is disabled with the tooltip `Reading the picture for Auto`;
at rest its tooltip is `Set the light and color from the picture`. If the photo's turn, flip,
straighten, crop or trim changes while it reads, or another photo is chosen, the reading is
dropped. A reading that fails changes nothing.

## Show Original and Revert to Original

Show Original (View ▸ Show Original / Show Edited, \\, the header toggle) shows the loupe's
photo without its edit until it is turned off, the edit changes, another photo is chosen
or the loupe is left. It is enabled only in the loupe, on an edited photo, with the crop
tool off; elsewhere its tooltip says `Open an edited photo in the loupe to show its
original`. The loupe marks it (DES-098).

Revert to Original (Photo ▸ Revert to Original, ⌘⇧R, the header button) removes the whole
edit — adjustments, crop, turns and flips — as one step (`Undo Revert to Original`), as
Photos does; on a trimmed video in the loupe it removes the trim. ⌘⇧R is Lightroom
Classic's Reset key, so Reveal in Finder takes Lightroom's ⌘R.

## The selected adjustment

Lightroom Classic's Develop keys move one control at a time: `,` and `.` (Photo ▸ Select
Previous / Next Adjustment) choose a control in panel order, wrapping, and `=` and `-`
(Increase / Decrease Adjustment) move it by its keyboard step (0.05 stop for Exposure, 1°
for Straighten, about 50 K for a RAW's temperature, 5 otherwise), each press one undo step
named for the control. The control last dragged becomes the selected one. The selected
control's row carries a light accent tint with its name in semibold, so it reads without
color (DES-024, DES-029), and scrolls into view. Double-clicking a control's name resets
that control alone (`Undo Reset Shadows`), as in Lightroom; VoiceOver offers the same as
the slider's `Reset` action.

A RAW's temperature slider, even in mireds, carries periodic labels under its track at
2500, 4000 and 10000 K, centered where the knob sits at those values (Sliders:
label a non-linear scale; `hig-validation.md` F-17).

## Behavior

- Dragging a slider renders the photo live in the loupe or compare pane. Letting go
  saves the change as one undo step, named for the control (`Undo Exposure`).
- A keyboard or accessibility step on a focused slider saves at once.
- `Reset` returns every control in its section to neutral as one step
  (`Undo Reset Crop`, `Undo Reset Light`, `Undo Reset Color`). White balance returns to as
  shot; Crop's Reset also clears turns, flips and straighten.
- Letting go of a crop drag saves it (`Undo Crop`); an aspect choice saves its fitted
  crop (`Undo Crop Aspect`); a turn or flip saves at once (`Undo Rotate Right`,
  `Undo Flip Horizontal`).
- With the picker armed, the loupe cursor is a crosshair, and one click makes that point
  neutral (`Undo White Balance`) and disarms the picker. Escape disarms it before
  Escape's other loupe meanings.
- Edit ▸ Undo and Redo move the panel's values with them when they change the photo it
  shows.

## Accessibility

The file name and section heading are headers. Each slider is labelled with its control
name and reads its formatted value. The name-and-value line is hidden from VoiceOver,
because the slider already says both. Tab moves through `Reset` and the sliders in
reading order (DES-080). Focus rings are the system's own (DES-081). No motion is added
(DES-070).
