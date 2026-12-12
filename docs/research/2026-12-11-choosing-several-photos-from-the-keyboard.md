# Choosing several photos from the keyboard, and what commands then act on

Date: 2026-12-11. Serves ADR 0085, APP-012 and APP-113.

## Question

With several photos selected in the loupe's filmstrip, which of them does a command act on? And
is there an established way to pick photos that are not next to each other with the keyboard?

## What Otos did

The installed app's log of one run held seven Copy commands, every one
`op=handOff.submit action=copy count=1 mode=loupe`, and each write accepted what it was given
(`requested=1 written=1`): the pasteboard was never the limit. `targetIDs(.current)` resolved the
loupe to the photo shown whatever was selected, and the filmstrip's key handler passed ←/→ on
without their modifiers, so ⇧→ was →.

## What other apps do

Documented, from the sources below (read as search extracts, not whole pages):

| App | ⇧-arrow | Move without selecting, then toggle | What a command acts on with several selected |
| --- | --- | --- | --- |
| Lightroom Classic | adds the previous or next photo to the selection | none found documented; `/` deselects the active photo | Grid: all. Loupe, Compare, Survey: flags, ratings, labels, metadata and Delete act on the active photo only. The active photo is the lightest cell; a click on another selected photo makes it active |
| Windows file lists | extends | Ctrl-arrow moves, Space or Ctrl-Space toggles | all selected |
| GNOME | extends | Ctrl-Space adds the focused item | all selected |
| Finder | extends (list, column and gallery views) | none in Apple's shortcut list: ⌘↓ opens the selected item, ⌘↑ the enclosing folder, Space is Quick Look; non-adjacent items are ⌘-clicked | all selected |

Forum threads show people surprised that Lightroom's Delete takes one photo of several in the
loupe; Adobe documents it as intended. Lightroom Classic has no command that copies photos as
files, so it sets no precedent for ⌘C.

Apple's own controls, probed on macOS 27 by sending key events to a multiple-selection
`NSTableView` and `NSCollectionView` with the fourth of ten items selected: ⇧-arrow extended the
selection in both. ⌘-arrow and ⌃-arrow moved the table's selection by one, as a plain arrow does,
and did nothing in the collection view. Space, plain or with the same modifier, never changed a
selection. Neither has a cursor apart from its selection.

Not established: what Finder itself and Photos do with these keys (neither was driven, and Apple's
Photos shortcut page could not be read), and whether Lightroom binds ⌘-arrows in a multiple
selection.

## Conclusions

- ⇧-arrow extending the selection is universal.
- Moving a cursor apart from the selection is a Windows and GNOME idiom, not a Mac one: Apple
  documents ⌘-click for photos apart, its controls have no such cursor, and ⌘Space is Spotlight's.
  Otos does not add it.

## Sources

- [Lightroom Classic: flag, label and rate photos](https://helpx.adobe.com/lightroom-classic/desktop/organize-photos-in-lightroom-classic/flag-label-rate-photos.html)
- [Lightroom: browse and compare photos](https://helpx.adobe.com/lightroom/help/browse-compare-photos.html)
- [Lightroom Classic: manage photos within folders](https://helpx.adobe.com/il_en/lightroom-classic/help/photos.html)
- [Lightroom Classic: keyboard shortcuts](https://helpx.adobe.com/fi/lightroom-classic/desktop/introduction-to-lightroom-classic/keyboard-shortcuts.html)
- [GNOME 2.0 accessibility guide: keyboard navigation](https://docs.oracle.com/cd/E19754-01/816-7282/keynav-21/index.html)
- [Directory Opus: selecting files with the mouse and keyboard](https://www.gpsoft.com.au/help/opus12/Documents/Selecting_with_the_mouse_and_keyboard.htm)
- [Mac User Guide: select items](https://support.apple.com/guide/mac-help/mchlp1378/mac)
- [Mac keyboard shortcuts](https://support.apple.com/en-us/102650)
