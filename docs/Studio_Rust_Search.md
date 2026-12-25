# Studio note reads through Rust

Alyona reads notes, the document and the secretary's questions in the Rust core
(`Rust/crates/wimm-core/src/alena/reader.rs`). One snapshot of the notes serves
`search_notes`, `notes_today`, `notes_last_hour`, `previous_note`, `read_note`
and the work session's note log. Studio calls the bundled
`libwimm_core.dylib`. The library is built from `Rust/` in this repository
(override with `WIMM_RUST_ROOT`). See [ADR 001](../Rust/docs/adr-001-shared-rust-core.md).
The Swift side is `AlenaReader` in `WimmInfrastructure`
(`Conversation/AlenaEngine.swift`), shared with
[Алёна on iPhone](Alena_On_iPhone.md), which links the same functions statically,
and with `wimm-cli eval tools`. The library is opened and called by `RustCore`
in `WimmDomain`.

`scripts/make_studio.sh -i` always packages the library and stops before it
touches the running Studio when one of the four functions is missing. The
packaging receipt includes the dylib contents. There is no Swift fallback: if
the library does not load, the log says why (`[Notes] rust_core failed: …`) and
Alyona answers nothing. When the library loads and only the notes cannot be
read, the note tool answers `error:` with the code, Alyona says so, and the
document tools still work. A private-mode refusal or a cancellation ends the
exchange.

A reader is opened for each question (`alena_open`) and closed at its end. At its
first note read Rust lists local files and checks original and sidecar stamps
(size, modification time and, on macOS, inode and change time). Unchanged
notes share their lazily folded text. Changed notes get new versions and
deleted notes drop out. Each reader excludes the note that asks and retains
a frozen snapshot, so pagination survives refreshes and idle eviction.
The notes kept for the next question are in memory only. `AlenaNotes` drops
them after 15 minutes without a question (5 minutes on the iPhone).

The ABI has four functions: `wimm_core_open_v1`, `call`, `free` and `close`.
`call` takes a JSON request with an `op` and answers `{"ok":{…}}` or
`{"error":{"code":…,"message":…}}`. Alyona's operations begin with `alena_`. The
codes and their fixed messages are in `studio.rs`. An error never carries note
text, a path, an ID or the query. Every operation that reads notes for a model
must state `"private":false`; without it Rust refuses before it touches the library.
The lists and the open note in the user's own windows (`view_ops.rs`) have no such field.
Studio asks again before each request to the model and before it shows a piece
of the answer.

The log line `[Notes] rust_snapshot notes=… failed=… open_ms=…` appears when a
reader first lists notes. `failed` counts files that could not be read. They
are tried again at the next question. `[Notes] rust_failed op=… code=…` names an
error.

`read_note` resolves IDs, unique prefixes and filenames among notes strictly
before the question. It answers with the same text as the agents' `get_note`:
current sidecar evidence and speaker labels. The rendered text is kept for
pagination. Membership is frozen at snapshot creation, but the file and sidecar
can change before the first full read.

Which files are notes is in
[ADR 001](../Rust/docs/adr-001-shared-rust-core.md#which-files-are-notes), the
order of the remaining work in the
[migration plan](../Rust/docs/migration-plan.md).

## Measuring a configured library

For an explicitly requested local measurement use
`scripts/measure_library_search.sh --read-only`. This is a standalone
Release reader outside XCTest. It uses StoragePaths and respects private
mode. It does not write notes or persist results, IDs or a disk cache.
The synthetic check below remains the automated regression suite.

The process `fresh` drops the kept notes before each question, `shared` keeps
them. Each performs nine rounds of four queries. The first call is reported
separately. Compare the medians of the eight following opening calls and
27 calls within a round. The shared process checks the first ten IDs
and total counts against a fresh load after measuring peak RSS. The
operating system file cache is left intact. This measures the reader,
not the model, UI or microphone.

A third process, `flow`, reads as a question does: a search, the first hit, a
period and today.

## Configured library, 2026-12-14

This run compared the reader of that day with the build before it, which read
notes in Swift. `flow` ran nine exchanges with four rotating queries. It
searched notes older than a week, read the first hit by ID, listed a
period and listed today. The table gives one paired run on the same Mac.
The first call used a fresh process. Warm values are medians of the next
eight exchanges in milliseconds. Each row has its own median.

| Operation | Previous first | Shared first | Previous warm | Shared warm |
| --- | ---: | ---: | ---: | ---: |
| Keyword search | 671 | 743 | 123 | 138 |
| Read first hit | 7203 | 147 | 1435 | 25 |
| Period | 27 | 2.8 | 24 | 2.8 |
| Today after other reads | 1.0 | 1.6 | 0.95 | 1.56 |
| Entire exchange | 7903 | 895 | 1581 | 169 |

Peak reader RSS was 598 MiB before and 402 MiB after, excluding the CLI
child. A separate run measured 475 and 375 MiB, with warm totals of 1587
and 162 ms. The previous build used Rust keyword search plus the Swift
CLI builder with in-memory reuse and its disk cache disabled. Installed
Swift builds can restore from disk, so cold times can differ.

Studio normally preloads today's list. Separate processes measured this
operation first, including file discovery. Swift took 1608 ms initially and 1397 ms warm. Rust took
678 ms initially and 123 ms warm. These times are independent of the
search-first sequence above.

## Synthetic Release baseline before cross-exchange sharing, 2026-12-14

Run `scripts/benchmark_studio_search.sh` to build the core and exercise
Studio's reader in XCTest (`StudioReaderTests`). The script generates 3,000
temporary Markdown notes (12 MiB). Four queries alternate for 40 warm calls
after the first. The script checks totals and the first ten IDs in order against
both Rust CLI and MCP. No live notes, cloud calls or microphone are needed. The
Swift rows below are from the reader that Studio no longer has.

| Reader | First call (ms) | Warm median (ms) | Warm p95 (ms) | Peak RSS (MiB) |
| --- | ---: | ---: | ---: | ---: |
| Swift, no disk cache | 632–671 | 21.72–22.07 | 22.74–23.23 | 106.3 |
| Swift, restored cache | 42–43 | 21.67–21.71 | 22.72–22.77 | 72.5 |
| Rust, per-exchange snapshot | 65–68 | 2.73–2.75 | 3.18–3.19 | 89.9–90.0 |

Ranges cover two consecutive runs. The first call includes loading and
search. The operating system file cache was left intact. RSS covers the
XCTest process only, excluding Swift's build child. Timings include page
encoding and the Swift/Rust crossing. The extra cost of the ABI alone was
not isolated. These figures do not predict end-to-end voice latency.

## Capture under load

Run `scripts/check_studio_capture_search.sh` after building the release
modules, Rust library and local Parakeet helper. It uses macOS speech
synthesis, 20 ms buffers at 48 kHz, CaptureSession, AAC and live Parakeet
with a temporary library of 14,000 synthetic notes. The input replaces
the hardware microphone. The run exercises the capture pipeline without
testing microphone permissions, device switching or Bluetooth latency.

On 2026-12-14, all 12 four-second recordings after warm-up decoded to
identical PCM. Four runs per mode produced the following medians from
the capture timing lines.

| Mode | File attached | First live text |
| --- | ---: | ---: |
| No search | 2 ms | 589.5 ms |
| Cold Rust search | 7 ms | 596.5 ms |
| Shared Rust cache | 2.5 ms | 572 ms |

The slowest file attachment was 23 ms with cold search. Pre-roll kept
the beginning of that recording. This is a local comparison, not a
latency guarantee.
