# ADR 001 — Shared Rust core for Studio, HUD, CLI and MCP

Accepted on 2026-12-14. Migration is incremental.

## Decision

Implement shared note behavior once in Rust. Studio, HUD, CLI and MCP call
the same library operations. Each client owns its presentation and interaction.
For example, the core decides which notes match and in what order. Studio
renders rows, the CLI prints results and MCP serializes them for an agent.

| Component | Responsibility |
|---|---|
| Rust core (`crates/wimm-core`) | Note identity, dates, types, storage reads, search, ranking and shared access rules. Write migration requires a separate ADR |
| CLI and MCP | Rust only. Parse requests, enforce interface permissions, call the core and format responses |
| Studio and iOS | Swift UI and platform lifecycle, with direct library bindings to Rust |
| HUD | Keep the current Rust/GPUI client. A native Swift HUD can call the same Rust operations |
| Apple services | Swift adapters for platform features such as Core ML transcription and CloudKit |

Library reads, search and basic MCP operations must run without Studio or a
Swift executable. A command that explicitly requests an unavailable provider
must report that capability as unavailable. Recording can still save audio.

## Transition

Today the Rust recorder uses the Swift `wimm-cli` for live and final Parakeet
transcripts. The final pass can write metadata itself. Keep this bridge until
the provider can return results for Rust to merge. Keep existing Swift CLI
commands available while their callers and behavior are being migrated.

Use the Swift implementation in `..` as the initial reference for
existing behavior. Add new shared rules in Rust and cover each migrated rule
with a regression test. The cutover for each operation includes retiring its
duplicate implementation after verifying the callers.

Apple apps call Rust through a small hand-written C ABI: four functions with
JSON requests and answers, described in
[Studio note reads](../../docs/Studio_Rust_Search.md). There is no binding
generator (decided 2026-12-22): new operations need no new C functions.

## First milestone — read and search parity

1. Build a synthetic library with Markdown, audio, a migrated iPhone filename
   and a Windows mirror with sidecars and text files only. Fix timestamps and time zone.
2. Run Swift and Rust readers against the same inputs on macOS. Compare
   normalized IDs, dates, types, selected text and ordered search result IDs.
   Include a Cyrillic query with ё/е and a date boundary. Compare the mirror
   with the full library using the [documented exceptions](windows-mirror.md).
3. Check in expected results so Rust can also run the suite without Swift.
   Provide one command for the comparison and run it in CI. An unexplained
   mismatch must fail with the case name, field and both values.
4. Route one Studio search path through Rust bindings. Verify the same query
   through Studio, CLI and MCP, with equivalent filters and permissions.

## Compatibility and rollout

Use Swift NoteRecall as the initial ranking oracle. Count non-overlapping
substring matches per query term, weighting title ×5, summary ×3 and body
×1 (at most ten body matches per term). Every term must match. An ID prefix
also qualifies without adding points. Break ties by descending capture date,
then ascending ID, including across page boundaries. Use [since, until).

Keep the existing Rust ё/е equivalence in both directions. Swift currently
distinguishes them. Record the two exact expected outputs in regression
tests. Any further deliberate difference needs a rationale and a test.
Two more existing Rust behaviors are retained. Empty queries return no
hits so blank input cannot list the library. Secondary OCR and live text
remain searchable so existing results are not lost. They share the body
cap. Swift NoteRecall searches only the selected body, title, summary and
ID, and its low-level search returns every note on a blank query.

### Which files are notes

Since 2026-12-22 Rust lists the notes Swift lists: files of the types Swift
supports, one file per recording, no canceled recordings, and Swift's rules
for the speech state, the duration and the text of an empty text file. Before
that, Rust also listed canceled recordings, stray files such as `.json`, and,
on Windows and Linux, `tif`, `bmp` and `heif` pictures. The remaining
differences are deliberate:

| Case | Swift | Rust | Test |
|---|---|---|---|
| Audio, picture, PDF or document without text | A placeholder such as "Transcription failed" | Empty text. For audio `speech` tells why | `recall_parity.rs` |
| Audio judged to have no speech, with a stored transcript | A placeholder | Keeps the transcript | `silent_audio_is_empty` |
| Date of a file whose name has none | The file's creation time | The same, unless the sidecar's `createdAt` is earlier or the creation time is later than the last change: then the file is a copy, and `createdAt` or else the last change counts | `note_date_ignores_copy_birthtime_newer_than_mtime` |
| Date of such a note whose file is not here (mirror) | Not listed | `createdAt`, which for an import can be the day it was imported | `an_import_keeps_the_date_of_its_file` |
| Preview of a search result | Around the first query word that occurs | Around the first matching word in the text | `a_preview_starts_at_the_first_match_in_the_text` |
| Date of a migrated `recording_…Z` file | The file's creation time | The date in its name | `recall_parity.rs` |
| A letter stored as two characters (`й` as `и` and U+0306, common in PDF texts) | Not found in notes | Found, in both spellings | `two_character_letters_are_found` |
| Note card with missing fields | The whole card is ignored | The fields that are there are used | `the_index_lists_what_the_library_does` |
| `_micro` audio whose original is gone | Not listed | Listed, it may be the only audio | `folds_derived_files_and_reads_bodies` |
| Sidecar without its file | Not listed | Listed (needed on the mirror), except in Studio and on the iPhone | `sidecar_only_mirror_matches_full_library_and_fallbacks` |
| Top-level `title` in the sidecar | Ignored | Comes first | `folds_derived_files_and_reads_bodies` |
| Text file that is not UTF-8, without a stored copy | A placeholder | Its readable parts | `an_unreadable_text_note_shows_its_stored_copy` |
| `speechStatus: noSpeech` (old spelling) | Judged by the transcript | `no_speech` | `silent_audio_is_empty` |
| `chars` in a listing | Characters as a reader sees them: a letter with its mark, a joined emoji or a Windows line end is one | Unicode code points | `chars_counts_code_points` |
| Recorded duration of zero | Zero | The next known duration | `speech_and_duration_follow_the_swift_order` |

### How one note is read

`get_note` answers as the Swift server does, byte for byte. The frozen answers
are in `tests/swift_evidence.json`. The calls where Rust answers differently
are listed with its exact answer in `tests/evidence_differences.json`:

| Case | Swift | Rust |
|---|---|---|
| Audio without text and without a verdict of silence | `(no text)` | `(no transcript yet)`: on a mirror it still waits for the Mac |
| Text file that is not UTF-8, without a stored copy | `(no text)` | Its readable parts, as in listings |
| A reference that fits no note or several | One sentence for both | Names the notes it fits |
| Name of a picture with letters such as `ё` | Split into letter and mark | As stored |
| Audio with an unreadable sidecar, on the mirror | Not applicable | Listed only under its sidecar's name, without text |

One more difference has no fixture: a repeat spelled with split letters
outside Russian, Ukrainian and German is printed again.

Note fingerprints have no listed differences: they are stored in the
secretary's marks. The two know different sets of letters only among Tangut
ideographs, Todhri and the newest Unicode versions. Both ignore card dates stored as
numbers, which is how Wimm writes them, because reading them would make
processed notes look changed.

`changed_notes` and `marked_notes` answer as the Swift server does, and
`get_note` has the same line about the mark (`tests/swift_marks.json`).
[ADR 002](adr-002-writes.md) covers setting marks. A marks file that is there but cannot be read is an
error, as in Swift. Deliberate differences: a note without text has an empty
preview instead of a placeholder, as in the table above, two refusals are
worded differently, a page size below one means the default, and on a mirror
whatever needs the marks is refused, because they stay on the Mac. A library
without an `AgentState` folder counts as a mirror here. `as_of` is cut to the
second, where Swift rounds up the last half millisecond. A cursor belongs to
the server that gave it: Swift's can be a microsecond off.

`retranscription_queue` and the lines about a retranscription in `get_note` and
`changed_notes` are Swift's too (same file). Differences: Rust finds the request
of a note by its file name instead of its whole path and refuses the tool on a
mirror.

`get_note_image` and `request_retranscription` answered as in Swift when the
Swift server went (compared until 2026-12-23). Differences: wrong arguments are refused in
other words, and a request finds an open one by its file name instead of its
whole path. In private mode both servers keep the queue and requests for the
model on the Mac, whose answers carry no note text.

For a secretary's run the page limit, the capability markers and the log of what
was read are Swift's as well: `tests/marks_parity.rs` compares the pages and
their receipts, `tests/evidence_parity.rs` the receipts of `get_note`.
`secretary_review_document` cuts the edits into the same pages, because Swift
counts them again after the run (`tests/marks_parity.rs`). For that both sides
have the same line comparison of their own: which of several shortest ones the
system's library picks is not specified. A note
whose media file is not here gets no receipt.

A file and its sidecar must spell their name in the same Unicode form. Swift
also pairs a composed name with a decomposed one. The Mac library had no such
pair on 2026-12-22. Rust does not read the old `~/Applications/Wimm/Recordings`
folder. The order of the remaining work is in the
[migration plan](migration-plan.md).

### The iPhone's notification extension

Since stage 8 the phone relay's note tools answer through Rust. Its answers keep
their form, and differ from the removed Swift reader (`VoiceNoteSearch`) as follows:

- Hits are ranked as for Alyona: a title counts five times, a summary three
  times. `е` and `ё` are equal, and the text in pictures and the live transcript
  are searched too.
- A silent recording is not in `recent_notes`. One that waits for its transcript
  is, with its live transcript or as "(no transcript yet)". Swift listed
  placeholders such as "Transcription failed".
- A note that changed after the app last ran is left out, as before. The log
  counts them (`stale`).
- The excerpt is cut around the longest word of the query that the text has, as
  in Swift. Alyona's starts at the first match.
- The simulator has no Rust library and answers `search_unavailable`.

The document tools (`phone_document.rs`) answer as the removed
`VoiceDocumentSearch` did, with these differences:

- A search names at most 20 left-out blocks per query. `omitted_total` gives
  their number when there are more: the relay has no tool that reads a block by
  its ID, and on a large document the IDs took the room of the text.
- What is cut to fit the relay is told: `blocks_left_out` for found blocks,
  `matches_total` for headings of the same title, `not_read` for sections, and
  `next_offset` after a shortened page. Titles are cut at 600 bytes.
- The document is parsed for every call, one call at a time, and nothing of it
  is kept between calls.

### Running the first comparison

Run `scripts/check-recall.sh` from `Rust/` on macOS with the
Swift packages in the parent directory (or set `WIMM_SWIFT_ROOT`). The Swift test
builds disposable notes and exports the inputs and results.
The script checks them against `crates/wimm-core/tests/swift.json`, and the
answers of the document tools, `get_note` and the tools for marks and changes
against the files beside it.
Rust reconstructs the same fixtures in full and mirror layouts and checks
both against that snapshot, including the reviewed exceptions above. Marks
exist only in the full layout.
CI uses `scripts/check-recall.sh --rust-only` with the frozen Swift reference.
Review snapshot changes against a live Swift run before accepting them.

The audio files are placeholders for sidecar reads. For the migrated
iPhone file, creation time matches the UTC filename. Swift can fall back
to creation time where Rust parses this name. A copied file with a changed
creation date still needs a decision. The mirror test checks file selection
on macOS, not a native Windows filesystem. Studio bindings and performance
measurements are separate steps.

Before the first Studio cutover, test private mode and tool permissions
at the agent boundary, including denied calls before library access.
Local UI access and agent access have different permissions. Compare cold
load, repeated search latency, peak memory and Swift binding overhead on
the same library and hardware. During recording, check capture start and
first live text timings and audio continuity with and without searches.
Keep the existing path until regressions are understood.

Prioritize operations with a second consumer. Verify tool coverage and
permissions before replacing Swift MCP. Keep Apple providers in Swift.

## Separate decision for writes

This ADR authorizes the read/search migration only. Existing writers
continue to operate. Before moving a Swift write path, a separate ADR
must cover bidirectional read/write compatibility, shared lock stripes,
unknown-field preservation, concurrent updates, transcript history,
sync tombstones and crash recovery. Test these on disposable libraries
before switching writers. [ADR 002](adr-002-writes.md) decides this for the
secretary's marks and lists what later writes need first.
