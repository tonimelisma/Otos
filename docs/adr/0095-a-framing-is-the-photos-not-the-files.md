# 0095. A framing is the photo's, not the file's

- Status: accepted
- Date: 2026-12-23

## Context and problem

An edit is one recipe in a file's row (ADR 0036), so a crop made while the camera's still was shown
was missing from the RAW and from the still Otos converted, and choosing another file to show the
photo changed what is in the picture. Light and color belong to a file: a RAW needs another
exposure than the JPEG the camera developed. What is in the frame does not. Serves ARC-075.

## Decision drivers

- Crop, level, turn and flip are one for the photo; every other adjustment stays the file's.
- What makes files one photo is derived, never stored, and depends on a setting (ADR 0052, ADR 0092).
- A crop is fractions of the frame, so it is right only on a file that shows the same frame.
- A file nobody edited must go on taking Auto by default (ADR 0075), crop or no crop.
- The photos cropped before keep the latest crop, and the catalog held no order of edits.

## Considered options

### The framing in columns of its own, written on every file of the photo (chosen)

- Good: a null recipe goes on meaning that nobody and nothing edited the file, so Auto, its
  release and "edited since the conversion" ask what they asked; the framing has its own act order.
- Bad: every read of a recipe reads two columns.
- Failure modes: a read that takes the recipe column alone shows the photo unframed;
  `EditSQL.recipeColumns` is the one spelling.

### The framing inside each file's recipe

- Good: no new column.
- Bad: a crop spread to a RAW nobody edited would be a recipe, so Auto would never be applied to it,
  and a converted RAW would count as edited since and ask to be converted again.
- Failure modes: each query that asks who made an edit has to look inside the JSON.

### Resolve the photo's framing in each read

- Good: written once.
- Bad: rendering, thumbnails, faces and export each read one row, and would need its stack first.
- Failure modes: a reader that forgets draws another picture than its neighbour.

## Decision

`media_asset.framing_json` holds a file's framing and `framing_sequence` the order of the act that
set it, taking it off included. `PhotoFramingSQL` is the one owner; what is one photo is
`PhotoFilesSQL`'s, which it shares with the choice.

- **An act** frames every file of the photo that shows the same frame, in the save's transaction,
  identical copies and the copies' photos included. Undo is an act as well.
- **The same frame** is the same upright width over height, within 0.5%: a RAW and its JPEG differ
  by a few pixels, the nearest aspect ratios of a camera by 6%. A file of another shape is framed
  apart. One whose size is not read yet waits, and its reading settles the photo.
- **The latest act wins** where files disagree. A row never framed has no act and decides nothing.
- **Joining, imports and launch** are settled by the pass and the landing of ADR 0092.
- **A conversion is developed whole** and takes its photo's framing, so its crop can still be
  changed. One developed with a crop in it, as `converted_recipe_json` tells, shows another frame:
  its photo's framing never reaches it.
- **Existing crops** are moved by v103, ordered by when each file's stored preview was written,
  which the save of an edit does. A RAW's is dated only while v102 (ADR 0094) still owes it a new
  preview: the redrawing has replaced the date after that, and a file without one comes first. The
  launch pass spreads them, since a migration does not know the pairing.

## Consequences

Cropping a photo owes a rendering of each of its files, which enrichment draws. Photos cropped file
by file take the latest crop on every file; the overruled one is logged and not kept. Where a
preview was drawn again after the edit, or is gone, the order of old crops is a best guess.

## Confirmation

ARC-075 by `OtosTests/PhotoFramingTests.swift`. `op=photo.settle` logs each launch pass and each pass
that changed a file, `op=photoFraming.settle phase=overruled` each framing replaced, and
`op=catalog.migration.photoFraming` how many crops v103 moved and how many had no preview to date them.

## Retirement proof

A catalog that stores which files are one photo, with the framing on the photo's row.

## Reversal plan

Write `framing_json` back into each file's recipe and frame the named row alone. Which files were
framed apart before is not kept.
