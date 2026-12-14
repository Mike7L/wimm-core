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

Use the Swift implementation in `../wimm-core` as the initial reference for
existing behavior. Add new shared rules in Rust and cover each migrated rule
with a regression test. The cutover for each operation includes retiring its
duplicate implementation after verifying the callers. Repository layout and
the choice of binding generator remain open.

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

### Running the first comparison

Run `scripts/check-recall.sh` from the Rust checkout on macOS with the
Swift checkout alongside it (or set `WIMM_SWIFT_ROOT`). The Swift test
builds six disposable notes in UTC and exports the inputs and results.
The script checks them against `crates/wimm-core/tests/swift.json`.
Rust reconstructs the same fixtures in full and mirror layouts and checks
both against that snapshot, including the reviewed exceptions above.
CI uses `scripts/check-recall.sh --rust-only` without the sibling checkout.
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
before switching writers.
