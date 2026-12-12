# 0085. The loupe hands over its selection and judges the photo shown

- Status: accepted
- Date: 2026-12-11

## Context and problem

The loupe holds two facts: the photo shown large, and the photos selected in its filmstrip. They
part as soon as a tile is ⌘- or ⇧-clicked. Every command resolved to the photo shown, so Copy
with several photos ringed copied one, and the filmstrip's arrows ignored ⇧, so several could not
be chosen from the keyboard at all. Two things need deciding: which fact each command reads, and
how the keyboard changes one without the other (APP-012, APP-113; the research is
`docs/research/2026-12-11-choosing-several-photos-from-the-keyboard.md`).

## Decision drivers

- What is ringed is what the user chose; a command that takes photos elsewhere must take them.
- A destructive or judging act never touches a photo the user is not looking at by surprise.
- Lightroom is the reference for culling; the Mac's and the mouse's selection rules for the rest.
- One resolver, whichever surface the command came from (APP-037).

## Considered options

### Hand-offs take the selection, judging takes the photo shown (chosen)

- Good: ⌘C copies what is ringed; X and Move to Trash act on the picture in front of the user, as
  Lightroom documents for its Loupe; stepping through a selected burst to judge it works.
- Bad: two target sets in one mode, which the filmstrip has to show (DES-126).
- Failure modes: someone who expects Move to Trash to take all the ringed photos gets one, and
  repeats it or goes to the grid. Nothing is lost.

### Every command takes the selection

- Good: one rule, the same as the grid's.
- Bad: the edit panel, crop and Info need one photo, so they would close over the photo on screen
  or need a second target anyway.
- Failure modes: a selection carried in from the grid, or left behind by a ⌘-click, is moved to the
  Trash or disliked while another photo is on screen.

### Every command takes the photo shown

- Good: nothing to explain.
- Bad: the rings in the filmstrip mean nothing.
- Failure modes: the one reported: several photos chosen, one copied.

## Decision

`MediaTarget` names both sets. `.handOff` — Copy, Share, Open, Open With, Export, Reveal in Finder
— is, in the loupe, every photo selected in the filmstrip in display order, or the photo shown when
none is. `.current` — Like, Not Rated, Dislike, Move to Trash, the edits, Info, People — is the
photo shown. In the grid and Compare the two are the same. A drag already carried the selection
(ADR 0028).

In the filmstrip ⇧-arrows move the range's free end and show the photo there, as they extend a
selection everywhere on the Mac. The free end is part of `GridSelection` (`rangeEnd`), because a
⇧-click moves it and leaves the photo shown where it was. Photos apart are ⌘-clicked: moving a
cursor without selecting and toggling with Space is a Windows and GNOME idiom that no Mac surface
was found to have, so the filmstrip does not add one.

## Consequences

Any new command names which set it takes. The filmstrip marks the photo shown whenever the
selection is not it alone. What reads the targets compares each set on its own: in the loupe one
can change while the other stays.

## Confirmation

`OtosTests/FilmstripSelectionTests.swift` (APP-012, APP-027, APP-113),
`CatalogWindowViewModelShareTests.eachModeSharesItsCurrentTargets` (APP-036).

## Retirement proof

Evidence that people mean the ringed photos when they judge or delete in the loupe, such as
repeated single deletes over one selection, would reopen the second option.

## Reversal plan

Make `.handOff` return `.current`'s answer, or the reverse; no data depends on either.
