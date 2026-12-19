# 0090. RAW settings in one tab, named by what goes to the Trash

- Status: accepted
- Date: 2026-12-18

## Context and problem

ADR 0089 put converting RAWs and `When a photo has more than one version, keep:` in Settings ▸ Import,
while the look a conversion is drawn with stood in Settings ▸ General (ADR 0088). The owner read
`JPEG or HEIF only` and could not tell what it did: it deletes, and what it deletes depends on whether
RAWs are converted. Nor did anything beside Convert say how the pictures would look, though an import
converts photos nobody has had the chance to edit and may then let their RAWs go. Serves APP-109,
APP-116, APP-117 and APP-118.

## Decision drivers

- What a choice deletes is read, not worked out.
- The look of a conversion is seen where the conversion is chosen.
- A conversion looks as the photo did in Otos.
- As few settings as say it (HIG Settings), in groups of what belongs together.

## Considered options

### One RAW Photos tab, three questions in order (chosen)

- Good: a RAW is a negative and its conversion a print: how it looks, whether a print is made, what
  goes to the Trash. The look stands above the conversion that uses it.
- Bad: people look for it in Import first, so Import has a button that opens it.
- Failure modes: a choice's words drift from what the policy does; a test holds them together.

### New words in the Import tab, with a link to the look in General

- Good: the smallest change.
- Bad: the look is still elsewhere, and General holds RAW settings of every other kind.

### One list of six outcomes

- Bad: six long rows to compare, and no place for the look.

### Ask at every import

- Good: nobody is surprised.
- Bad: a question about every card for an answer that does not change.

### A look for conversions alone, apart from the one Otos shows

- Bad: a photo shown with Normal would come out as Vivid, from two settings that look the same.

### Converting log and HLG video too

- Bad: an edited video is encoded at its source's bitrate, so nothing is saved
  (`docs/research/2026-11-29-edited-video-bitrate.md`), 4K takes longer to encode than
  it lasts, and the room to edit is lost. Copy, share and export already make the finished file.
  Smaller videos would be a feature about compression, for every video.

## Decision

- **Settings ▸ RAW Photos** holds the look of unedited photos, `On Import` (what to convert to, what
  to move to the Trash), the copy and share format, and whether a RAW and its JPEG or HEIF are one
  photo. Import opens it with a button.
- **The words name what goes to the Trash** and follow whether RAWs are converted
  (`RawVersionChoice.trashTitle`), in Settings, the sheet and the import bar. What the choices do is
  ADR 0089's, unchanged.
- **Convert and its format are one pop-up**, `Don’t convert`, `HEIF` or `JPEG`.
- **RAWs and camera videos each have their own Auto by default** (`DefaultAutoSetting`): None, Normal
  or Vivid for RAWs, on or off for videos. With None the Auto button uses Normal.
- **Manage RAW Versions** says which look unedited photos are converted with.

## Consequences

- Schema v98 splits the one switch, and no photo is drawn again.
- A person whose switch was off with Vivid named gets Normal from the Auto button; its menu still
  offers Vivid.
- A conversion made before the look was changed keeps the look it was made with.

## Confirmation

- `RawVersionPolicyTests` (APP-118): each name against the files the policy lets go.
- `DefaultAutoTests`, `CatalogStoreSchemaMigrationTests` (APP-109): each kind's own choice, and v98.
- `CatalogWindowViewModelRawVersionsTests`, `ImportBarPresentationTests` (APP-117, APP-118): the
  sheet's lines and the bar's.

## Retirement proof

People who still cannot say what a choice deletes, or who look for the look of a conversion elsewhere.

## Reversal plan

Move the sections back to Import and General; a migration joins the two choices again.
