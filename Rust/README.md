# Wimm in Rust

A Rust port of the Wimm capture path: record voice notes with live text and an
on-device Parakeet transcript, read and search the note library, serve it to an
agent over MCP, and a floating HUD built with GPUI.
Capture and the HUD run on macOS (AudioToolbox, CoreAudio) and on Windows
(WASAPI, Opus only, no transcription there: see [Windows](#windows)); the
read-only CLI and MCP server (`notes`, `mcp`, `info`) also build on Linux.

| Crate | What it is |
|---|---|
| `crates/wimm-core` | Library layout, sidecars, recorder (cpal → AAC/ADTS), transcription through the Swift CLI, recall, MCP server; and what Studio, the iPhone and `wimm-cli` call over the C ABI (`src/studio.rs`): the note lists and the open note, Alyona, the secretary, the document, sync, Trash, costs |
| `crates/wimm-cli` | `wimm`: `record`, `transcribe`, `devices`, `notes …`, `mcp`, `hud`, `info` |
| [`crates/wimm-worker`](crates/wimm-worker/README.md) | Studio helper for the local assignment queue, headless execution and the Herdr link to other machines (Unix) |
| `crates/wimm-hud` | `wimm-hud`: GPUI panel that rests as a pill on a screen edge — record button, timer, level meter, live text, the notes and a reader |

See [ADR 001: Shared Rust core](docs/adr-001-shared-rust-core.md) for the
target architecture and the first Studio compatibility milestone.

## Build

Run the commands below from `Rust/` in the Wimm repository.

```bash
. "$HOME/.cargo/env"        # rustup was installed without touching the shell profile
cargo build --release       # target/release/wimm, target/release/wimm-hud
cargo test --workspace
```

To launch the HUD from the Dock, Launchpad or Spotlight, build `~/Applications/Wimm HUD.app`
(icon `assets/Wimm.icns`, made from the Wimm artwork by `scripts/make_icon.py`):

```bash
scripts/make_app.sh            # cargo build --release, then the bundle; --no-build to reuse the binary
```

The app opens **Studio's library** (`~/Library/Application Support/Wimm`, set as
`WIMM_BASE_DIR` in its `LSEnvironment`), unlike the CLI; `WIMM_APP_LIBRARY=DIR
scripts/make_app.sh` builds it for another one.

GPUI is built with `runtime_shaders`: Xcode 26 ships without the Metal
Toolchain, so shaders compile at launch instead of at build time.

## Which library

The on-disk format is the Swift apps' (`Recordings/<file>` + `<base>.meta.json`),
but the default library is **separate**: `~/Library/Application Support/WimmRust`.
Point at another one with `--library DIR` or `WIMM_BASE_DIR`:

```bash
wimm --library "$HOME/Library/Application Support/Wimm" info   # the real library, read-only command
```

Writes into a shared library are safe to interleave with the Swift apps: every
sidecar write merges under the same cross-process `flock` stripe files
(`<Darwin temp dir>/wimm-sidecar-locks/sidecar-NN.lock`), and nothing here edits
or deletes an existing note.

## Use

```bash
wimm devices                         # microphones, * = system default
wimm record                          # until Enter or Ctrl-C; prints the file path
wimm record --seconds 30 --device "MacBook"
wimm record --no-live --no-transcribe   # audio only
wimm transcribe 49962B66             # Parakeet over an existing recording
wimm notes recent --days 7
wimm notes search подписка журнал    # every word must occur; endings are ignored
wimm notes get 49962B66              # id, id prefix or file name; --full for long text
echo "# Итог" | wimm notes create --title "Итог"
wimm hud [--record] [--edge top]     # or run wimm-hud directly; --no-island for a free panel
```

A recording is `Wimm_<yyyy-MM-dd_HH-mm-ss>_<id>.aac` — AAC in ADTS at 96 kbps,
readable after a crash — with a sidecar carrying `recordingId`, `createdAt`,
`fileExtension`, `origin`, `audioInput` and `duration`. A microphone below
44.1 kHz (Bluetooth headset) is written at 48 kHz.

### Transcription

Parakeet runs in the Swift `wimm-cli` (CoreML models of FluidAudio); this port
only pipes audio to it and reads the result. Both texts stay on the Mac.

- **Live** — the words heard while recording. The recorder sends its audio to
  `wimm-cli live` (mono float32 PCM on stdin, JSON lines back) and stores the
  final text as `transcription.localTranscript`, the way Studio does. `wimm
  record` shows the last words beside the meter, the HUD in its status line.
- **Local** — a Parakeet run over the finished file: `wimm-cli transcript
  retranscribe <file> --model parakeet:ultra --apply`, which
  writes `provider: parakeet` into the sidecar. `wimm record` waits for it; the
  HUD starts it as a process of its own, so it survives closing the HUD.

The CLI is `$WIMM_SWIFT_CLI`, else `wimm-cli` on `PATH`, else
`~/.local/bin/wimm-cli`; it needs the `live` subcommand
(`Sources/WimmCLI/Commands/Live.swift` in `..`). Without it, or with an
older build, notes are recorded with no live text. `WIMM_LIVE=0` turns live text
off. Each helper process loads the model anew (10 s or more, over a minute the
first time after a build): `wimm record` gets its first words late — nothing is
lost, the text catches up — while the HUD keeps one helper loaded ahead of the
next note.

```bash
cargo run -p wimm-core --example live_replay -- speech.raw 48000   # the live path without a microphone
```

### HUD

The HUD is an island, as in Studio (`HUDIsland.swift`, `ResponsiveHUDPanel.swift`):
a 56 × 18 pill flush with an edge of the screen's visible frame, a little
see-through, red while recording with the sound running out from its middle.

- Point at the pill and the panel opens from it; move away and it closes.
- A click inside the panel (anywhere but the bar with the record button) pins it
  open; ↕ in the bar collapses it again.
- A click on the pill starts and stops a recording without opening anything; a
  right click opens the panel pinned.
- Drag the pill or the panel by its background: on release it attaches to the
  nearest edge and keeps its place along it. On the top edge the bar is at the
  top of the panel, and on the top and bottom edges the record button is in the
  bar's middle, so it is under the pointer where the pill was.
- The edge and the place along it are remembered (`defaults read wimm-hud`);
  `--edge top|bottom|left|right` puts the pill in the middle of an edge.

`--no-island` gives the old free panel, dragged by its background. The pill does
not take the keyboard when it starts; Space works once the panel was clicked.

Space starts and stops a recording; while it runs, the status line shows the
last words heard. Clicking the microphone name steps through the inputs; ⌘Q, ⌘W or × quit. Quitting — also by SIGTERM/SIGINT — saves a
recording in progress.

The island's rules live in `crates/wimm-hud/src/island.rs` (frame math and the
hover, pin and drag state machine, tested without a window); `native.rs` is the
AppKit part GPUI does not offer — placing the window, its opacity, the pointer
outside it.

Above the bar is the whole library, newest first, one line per note; it scrolls
and picks up notes made elsewhere within about five seconds. A click opens a
note in a taller panel: its title, then each text under its own label — the
model-written summary, the transcript or document text, what was heard while
recording, text read off an image. Esc or «‹ Список» returns to the list. Text
past 20 000 characters is cut with a pointer to `wimm notes get --full`.

### MCP

```bash
claude mcp add wimm-rust -- "$PWD/target/release/wimm" mcp
# against the real library:
claude mcp add wimm-rust -e WIMM_BASE_DIR="$HOME/Library/Application Support/Wimm" -- …/wimm mcp
```

Tools: `search_notes`, `recent_notes`, `get_note`, `changed_notes`,
`marked_notes`, `retranscription_queue`, `create_note` (`get_note` is
`crates/wimm-core/src/evidence.rs`) — and the five read-only
document tools `document_outline`, `document_section`, `document_find`,
`document_blocks` and `document_open_items`
(`crates/wimm-core/src/document.rs`). They
read one document and take no path: `WIMM_DOCUMENT`, else the single `.md`
file a mirror keeps beside `Recordings/`, else the document
open in Studio, which the Swift `wimm-cli` names on each call. `WIMM_MCP_TOOLS=a,b` limits the
tools. Three more exist only when named there, because they write: `mark_notes`,
`set_pass_boundary` and `request_retranscription`
([ADR 002](docs/adr-002-writes.md)). Do not name them
for the real library before the user has agreed to that. `get_note_image` and
`request_retranscription` need the Swift `wimm-cli` (`$WIMM_SWIFT_CLI`, as above),
which draws the pictures and transcribes
(`crates/wimm-core/src/helper.rs`). For a secretary's run
`WIMM_MCP_PAGE_LIMIT` caps every page of notes, and `WIMM_SECRETARY_READ_LOG`
names the file that records what was read
(`crates/wimm-core/src/receipts.rs`). `WIMM_SECRETARY_REVIEW` adds
`secretary_review_document`, which shows the run's edits to the document
(`crates/wimm-core/src/review.rs`). In private mode (`WIMM_PRIVATE_MODE=1`, or
Studio's switch in `group.com.wimm.app`; `WIMM_DEFAULTS_SUITE` names another
settings suite) every tool refuses except the transcription queue, which takes
only the model on the Mac. After ten minutes without a request the
server drops its notes from memory (`WIMM_MCP_IDLE_RELEASE_SECONDS`, 0 keeps
them). `wimm mcp --check` only says whether the
tools named in `WIMM_MCP_TOOLS` can be served from this library. `wimm-cli mcp` asks this before it
becomes this server, the only one since 2026-12-23;
`scripts/test_mcp_rust_handoff.py` checks the two together.

### Windows mirror (Tailscale)

`wimm` reads `Recordings/` directly from `.meta.json` / `.metadata.json` sidecars
and text notes (`.md` / `.txt`) even when audio, image, and PDF originals are not
copied. Using `fileExtension` on sidecars (with fallback to `recordingURL`,
`audioPath`, and `sourcePath`), it computes the exact same note IDs and kinds as
Wimm Studio.

Mirror sidecars, text notes, and an optional personal Markdown document to an
always-online Windows PC over Tailscale with
[`scripts/sync_mirror.sh`](scripts/sync_mirror.sh) (manual or scheduled via
`launchd`), then build and run read-only `wimm.exe mcp` natively on Windows
(`WIMM_BASE_DIR=C:\Users\<User>\WimmData`,
`WIMM_MCP_TOOLS=search_notes,recent_notes,get_note`).

See [`docs/windows-mirror.md`](docs/windows-mirror.md) for the full setup guide
(`rclone` SFTP, `launchd`, `fileExtension` backfill, Windows build, and
verification).

```bash
# Example using rclone SFTP over Tailscale:
WIMM_DOCUMENT="/path/to/personal-doc.md" \
WIMM_SYNC_DEST="rclone:<windows-host>:/C:/Users/<User>/WimmData" \
scripts/sync_mirror.sh
```

```powershell
# Native Windows CLI & read-only MCP:
wimm.exe --library C:\Users\<User>\WimmData info
wimm.exe --library C:\Users\<User>\WimmData mcp
```

## Windows

`wimm record`, `wimm devices`, `wimm hud` and `wimm-hud.exe` work on Windows.

- **Audio** is Ogg Opus only (24 kbps mono, 48 kHz, as the Mac's `--format
  opus`): the microphone is read through WASAPI, resampled and encoded by
  libopus built from Rust sources (`unsafe-libopus`), so no C toolchain or DLL
  is needed (`crates/wimm-core/src/audio_windows.rs`). AAC stays with the Mac.
- **No text.** Parakeet runs in the Swift CLI; a note recorded here has no live
  text and no transcript until the Mac has it.
- **In a mirror** (a library with the `.wimm-outbox` marker) a recording is not
  written into `Recordings/`: the audio and its sidecar are queued in `Outbox/`
  and a version 2 message is written last. The Mac's mirror sync imports the
  note (`notes import-outbox`), Studio transcribes it like any note without a
  file run, and the next sync brings its sidecar back. Until then the note is
  listed here as pending under the id it will keep. A recording that a crash
  left without a message is announced when the next one starts.
- **HUD.** The island works as on the Mac, without the window's opacity and
  shadow and without the slide animation. Its place and the audio format are
  kept in `%APPDATA%\wimm-hud\settings.json`. Ctrl+Q quits.

## Not ported

The programs `wimm` and `wimm-hud` have no cloud transcription, speaker split,
silence splitting, sync, secretary, Alyona or location stamps. The core holds the
rules of most of these for the Apple apps, which bring the connections, CloudKit
and Core ML.
Without the Swift `wimm-cli`, notes recorded here have no transcript until a
Swift app transcribes them.
