# Studio keyword search through Rust

Studio runs Alyona's keyword `search_notes` directly through the bundled
`libwimm_core.dylib`. The library is built from the sibling `../wimm_rust`
checkout (override with `WIMM_RUST_ROOT`). See ADR 001 in that checkout.

The standard `scripts/make_studio.sh -i` package includes Rust. For a
Swift-only build use `WIMM_STUDIO_RUST_SEARCH=0 scripts/make_studio.sh -i`. The packaging receipt includes
the dylib contents. Setting `WIMM_STUDIO_RUST_SEARCH=0` at launch disables
the bundled backend. Missing or incompatible symbols leave Swift active.
An error during a Rust search fails that request.

VikContextTools checks access before and after each read. Studio owns a
single actor for the shared Rust cache. At the first keyword search of each
exchange, Rust lists local files and checks original and sidecar stamps
(size, modification time and, on macOS, inode and change time). Unchanged
notes share their lazily folded text. Changed notes get new versions and
deleted notes drop out. Each exchange excludes its own source and retains
a frozen snapshot, so pagination survives refreshes and idle eviction.
The shared cache is memory-only and expires after 15 minutes without a
search. Switching library roots also drops the previous cache.

Only a page crosses the ABI. Period-only listings and full note reads use
the existing Swift reader and may load a second library. Rust-enabled
Studio skips speculative Swift whole-library prewarming.

## Measuring a configured library

For an explicitly requested local measurement use
`scripts/measure_library_search.sh --read-only`. This is a standalone
Release reader outside XCTest. It uses StoragePaths and respects private
mode. It does not write notes or persist results, IDs or a disk cache.
The synthetic check below remains the automated regression suite.

The three processes run Rust with eviction before each exchange, Rust
with shared entries and Swift in process with disk caching disabled.
Each performs nine exchanges of four queries. The first call is reported
separately. Compare the medians of the eight following opening calls and
27 within-exchange calls. The shared process checks the first ten IDs
and total counts against a fresh load after measuring peak RSS. The
operating system file cache is left intact. This measures the reader,
including Swift/Rust page conversion, not the model, UI or microphone.

## Synthetic Release baseline before cross-exchange sharing, 2026-12-14

Run `scripts/benchmark_studio_search.sh` to build the two checkouts and
exercise the Studio tool in XCTest. The script generates 3,000 temporary
Markdown notes (12 MiB) and runs each backend in a separate process.
Four queries alternate for 40 warm calls after the first. The script checks
totals and the first ten IDs in order against both Rust CLI and MCP.
No live notes, cloud calls or microphone are needed.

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
