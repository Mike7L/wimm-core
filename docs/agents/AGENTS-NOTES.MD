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

Use the sidecar writers in [AGENTS.md](../../AGENTS.md). Keep both the
`NSLock` and `SidecarFileLock` cross-process `flock` with stripes in Darwin
user temp storage. `RecordingMetadata.save()` merges only its own keys and
preserves dictionary `transcription`.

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
| Recall content (`NoteBuilder`, `NoteContent`, `RecallNote`, folding, `NoteFingerprint`) | `LibraryRecallSource.cacheBuilderVersion` for `SecretaryRecallCache/` and `SecretaryPassMemo` |
| What Rust reads a note into (text, date, folding, empty notes) | `RULES` in `Rust/crates/wimm-core/src/phone.rs` for `Cache/VoiceSearch/notes-v1.snapshot`. A test pins it |
| `NotePassFacts` or `needsPass` | `NoteFingerprint.passFactsVersion` |
| `StudioLibraryNote` title, label, timeline kind/minutes, date or ID | `StudioLibraryCache.projectionVersion` for `Cache/StudioLibrary/projection.bin` |

## Migrating old attachments

Only the migration may read `attachments`. Never restore `Attachments/`,
emit `.attachment` bundles or group by `_Attach_` in a reader, listing or
`FileStore.metadataURL`. Migrate via `notes split-attachments`, iPhone launch
or sync install.

- For listed files use `AttachmentSplitMigration.splitSyncedParent` and
  `splitParentOfSyncedChild` for late children. Drop `resume` and `trashed`
  entries before checking files. After an unchanged launch scan,
  `LaunchSplitGate` waits for a new build or seven days.
- Only `AttachFileSplit` reads unlisted `{base}_Attach_*` files, including
  legacy incoming `.attachment` files. Back up exact copies, fill a note
  missing its media, otherwise create a separate note. Move stranded marks
  to the displayed file (`moveLeftMarks`).
- `SplitMarkInheritance` can carry applied/noise status. Never reuse an
  `S…` number. Keep split notes local during [sync catch-up](AGENTS-SYNC.MD).
- Retire the migration only after both devices report zero remaining
  per the [checklist](../One_Note_One_Media_Decision_2026-11-09.md).
