# Note storage and recall

## Reading or displaying a note

- Resolve kind and body through `WimmDomain.NoteContent`. For `txt/md/markdown`
  read the file. Never copy the body to a sidecar or add reader-specific
  extension checks. Lost media becomes a plain `.txt` with a header line,
  without a `mediaLost` key or special state. Keep local, unsynced body
  versions in `NoteHistory/`.
- Use the text preview or media type and time as the label on both platforms.
  Keep old cards readable. No title editing or cloud NoteCard per note.
  Descriptions and dispositions belong to the secretary's document.
- Use the note ID for row identity. `FileRepository` can lag by one second.
  Parse all three legacy filename shapes, including seconds.
- Group by time, `[[links]]` and the document. No group field. Fold only
  derivatives (`_micro`, `_mini`, `_screenN`, a PDF's `{base}.heic`).
  `{base}_paste_…_Text.txt` is its own note. Keep letters, cases and trips
  as files in `_ME`.

## Writing metadata

Swift writes a sidecar only through `NoteChange`, which asks the Rust core
(`note_change`). The rules and the lock are there: a cross-process `flock`
with stripes in Darwin user temp storage, shared with older builds. Without
a core (the iOS simulator) or for a file outside `Recordings/` nothing is
written and the call fails, so ask `NoteChange.writer(of:)` before paying a
model for a text.

| Field | Source |
| --- | --- |
| Filename date | Creation time. For imported photos/video use shooting time from `MediaOrigin`, falling back to import time (share inbox uses `sharedAt`). |
| `addedAt` | Import moment via `NoteAddedDate`. Print `added:` in reads and packets. |
| `location` | Stamp once with `NoteLocation.stamp`. For new captures use nonblocking `DeviceLocation` if allowed. For imported photos/video use only `MediaLocation` embedded in the file. Print `location:` in reads and packets. |

Leave dates mentioned in content to the secretary. Never derive addresses
or links to people from coordinates. P/O cards are a reviewable projection.
Code stores, validates and displays cards without linking notes to people or
merging or splitting cards. See [voice tags](AGENTS-AUDIO.MD).

## Invalidate caches when the same files would give a different result

| Changed result | Version to raise |
| --- | --- |
| Swift recall content (`NoteBuilder`, `NoteContent`, `RecallNote`, folding, `NoteFingerprint`) | `LibraryRecallSource.cacheBuilderVersion`. A test pins it, but no command writes that cache any more; both go with `LibraryRecallSource` |
| What Rust reads a note into (text, date, folding, empty notes) | `RULES` in `Rust/crates/wimm-core/src/phone.rs` for `Cache/VoiceSearch/notes-v1.snapshot`. A test pins it |
| `StudioLibraryNote` title, label, timeline kind/minutes, date or ID | `StudioLibraryCache.projectionVersion` for `Cache/StudioLibrary/projection.bin` |

## Old attachments

The migrations are done and deleted ([how it ended](../One_Note_One_Media_Decision_2026-11-09.md)).
A sidecar with `attachments` holds an unknown key that nobody reads: leave it.
Never restore `Attachments/`, emit `.attachment` bundles or group by `_Attach_`
in a reader or listing. Never reuse an `S…` number. Notes with `splitFrom` or
`sameBaseSplit` stay local in [sync](AGENTS-SYNC.MD).
