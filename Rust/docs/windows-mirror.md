# Windows Sidecar Mirror (Tailscale)

Keep an always-online Windows PC synchronized with your Mac's Wimm Studio
library so local agents (e.g. Herdr) can read your personal Markdown document
and search/read notes even when the Mac is asleep.

## Architecture

```
Mac (source of truth)                         Windows (always-online mirror)
─────────────────────────────────────         ──────────────────────────────────
~/Library/Application Support/Wimm/           C:\Users\<User>\WimmData\
  Recordings/                                   Recordings\
    *.meta.json / *.metadata.json  ──rclone──▶    *.meta.json / *.metadata.json
    *.md / *.txt / *.markdown      ──(SFTP)──▶    *.md / *.txt / *.markdown
    (*.aac / *.m4a / *.pdf / *.heic skipped)
                                              C:\Users\<User>\WimmData\
/path/to/personal-doc.md           ──────────▶    <personal-doc>.md
                                                        │
launchd (every 120 s) runs scripts/sync_mirror.sh       ▼
                                              wimm.exe mcp (read-only)
```

- **One-way mirror, Mac as source of truth.** Only sidecars and text notes are
  copied (no audio, images, or PDF binaries). What Windows makes (agent notes,
  voice recordings) waits in `Outbox/` until the Mac imports it (steps 8 and 9).
- **Zero intermediate format.** Windows reads the exact same `.meta.json` /
  `.metadata.json` / `.md` / `.txt` files that Wimm Studio writes.
- **Native Windows binary.** `wimm-core` and `wimm-cli` compile natively on
  `x86_64-pc-windows-msvc` (`crates/wimm-core` gates macOS-only audio,
  transcription, and HUD modules under `#[cfg(target_os = "macos")]`).

## Sidecar-First Parity with Wimm Studio

When audio, image, and PDF originals are omitted from the mirror, `wimm`
reconstructs each note's identity (`stable_id`), `file_name`, and `NoteKind`
directly from its sidecar:

1. **Extension inference** (`crates/wimm-core/src/library.rs`):
   - `fileExtension` (stamped automatically by Wimm Studio in
     `FileStore.mutateMetadata` / `MarkdownNoteCapture` and by Rust in
     `RecordingIdentity::persist` / `markdown::save`)
   - Fallback to path extensions in `recordingURL`, `audioPath`, `sourcePath`
   - Fallback heuristic when no extension is present (`transcription` /
     `duration` → `audio`, `ocr.text` → `image`, `document.text` → `document`)
2. **Exact `stable_id` parity**:
   - `Store::relative_path` normalizes `\` to `/` on Windows before hashing.
   - `canonical_legacy_note_path` restores `Recordings/recording_YYYY-MM-DDTHH:MM:SSZ…`
     before computing MD5 so migrated iPhone files keep their Swift `stableUUID`.
   - `NoteHead::id` hashes `dir/<file_name>`, matching full `Note::id`.
3. **Date resolution on mirrored filesystems**:
   - `date_from_file_name` parses `Wimm_YYYY-MM-DD_HH-MM-SS_*`,
     `Wimm_YYYY-MM-DD_HH-MM_*`, `Wimm_Stream_YYYYMMDD_HHMMSS_*`, and legacy
     `recording_YYYY-MM-DDTHH-MM-SSZ` (UTC → local).
   - `note_date` ignores filesystem creation time (`birthtime`) when it is
     newer than `mtime` (`created <= updated`), preventing SFTP copy timestamps
     on NTFS from overriding older capture dates.

### Known differences on the mirror

- **Legacy attachments without sidecars:** Non-text files (`.docx`, `.pdf`,
  audio, images) in `Recordings/` that have no `.meta.json` / `.metadata.json`
  are excluded by the mirror filter and only appear on the Mac.
- **Undated files without `createdAt`:** For imported files whose name carries no
  date and whose sidecar has no `createdAt`, Windows falls back to the preserved
  `mtime` (`updated`) rather than the Mac's local filesystem `birthtime`.

## Setup

### 1. Prerequisites

- **Tailscale** active on both Mac and Windows.
- **Windows:** OpenSSH Server enabled with public-key authentication (`~/.ssh/id_ed25519`
  in Mac's `ssh-agent`), plus the Rust toolchain (`cargo`, `rustc`) for building
  `wimm.exe`.
- **Mac:** `rclone` installed (`brew install rclone`).

Add a host alias in `~/.ssh/config` on the Mac:

```sshconfig
Host <windows-host>
  HostName <tailscale-ip>
  User <User>
```

Verify SSH/SFTP connectivity (`ssh -o BatchMode=yes <windows-host> echo OK`).

### 2. Backfill `fileExtension` on existing Mac sidecars (one-time)

If your library predates `fileExtension` stamping, close Wimm Studio and run the
backfill script from the `wimm-core` repository:

```bash
# Preview changes (read-only):
python3 ../scripts/backfill_file_extension.py

# Apply in place (atomic writes, preserves file permissions and mtime):
python3 ../scripts/backfill_file_extension.py --apply
```

Then rebuild and launch Wimm Studio (`../scripts/make_studio.sh`) so
new notes and metadata updates automatically stamp `fileExtension`.

### 3. Configure `rclone` SFTP on the Mac

When your SSH key is passphrase-protected and loaded into macOS `ssh-agent`,
configure `rclone` to use the agent and verify host keys via `~/.ssh/known_hosts`:

```bash
rclone config create <windows-host> sftp \
  host=<tailscale-ip> \
  user=<User> \
  port=22 \
  shell_type=none \
  key_use_agent=true \
  known_hosts_file="$HOME/.ssh/known_hosts"

rclone lsd <windows-host>:/C:/Users/<User>
```

### 4. Run the initial mirror sync

[`scripts/sync_mirror.sh`](../scripts/sync_mirror.sh) takes a per-destination lock
(`shlock` on macOS, directory fallback elsewhere) so overlapping runs exit cleanly, filters
`Recordings/` to `*.meta.json`, `*.metadata.json`, `*.md`, `*.txt`, and
`*.markdown` (with deletion propagation), and optionally copies your personal
Markdown document:

```bash
rclone mkdir "<windows-host>:/C:/Users/<User>/WimmData/Recordings"

WIMM_DOCUMENT="/path/to/personal-doc.md" \
WIMM_SYNC_DEST="rclone:<windows-host>:/C:/Users/<User>/WimmData" \
scripts/sync_mirror.sh
```

Other supported `WIMM_SYNC_DEST` transports (pass `--dry-run` to preview):
- **Mounted Windows SMB share:** `WIMM_SYNC_DEST="/Volumes/WimmData"` (uses `rsync -rt --delete-delay --inplace`)
- **`rsync` over SSH:** `WIMM_SYNC_DEST="<User>@<windows-host>:/c/Users/<User>/WimmData"` (uses `rsync -az --delete-delay`)

### 5. Enable automatic periodic sync (`launchd` on Mac)

Create `~/Library/LaunchAgents/com.wimm.sync-mirror.plist` (macOS `launchd`
GUI agents automatically inherit `SSH_AUTH_SOCK` for `rclone` agent auth):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.wimm.sync-mirror</string>
	<key>ProgramArguments</key>
	<array>
		<string>/path/to/wimm-core/Rust/scripts/sync_mirror.sh</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>WIMM_LIBRARY</key>
		<string>/Users/<mac-user>/Library/Application Support/Wimm</string>
		<key>WIMM_DOCUMENT</key>
		<string>/path/to/personal-doc.md</string>
		<key>WIMM_SYNC_DEST</key>
		<string>rclone:<windows-host>:/C:/Users/<User>/WimmData</string>
	</dict>
	<key>StartInterval</key>
	<integer>120</integer>
	<key>RunAtLoad</key>
	<true/>
	<key>StandardOutPath</key>
	<string>/Users/<mac-user>/Library/Logs/wimm-sync-mirror.log</string>
	<key>StandardErrorPath</key>
	<string>/Users/<mac-user>/Library/Logs/wimm-sync-mirror.log</string>
</dict>
</plist>
```

Load and inspect the agent:

```bash
launchctl bootout "gui/$(id -u)/com.wimm.sync-mirror" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.wimm.sync-mirror.plist"
launchctl print "gui/$(id -u)/com.wimm.sync-mirror" | head -n 20
```

### 6. Build `wimm.exe` on Windows

From `Rust/` in the Windows checkout of `wimm-core`:

```powershell
cargo test -p wimm-core -p wimm-cli
cargo build --release -p wimm-cli
```

From macOS you can also verify Windows cross-compilation without touching Windows:

```bash
rustup target add x86_64-pc-windows-msvc
cargo check -p wimm-cli --target x86_64-pc-windows-msvc
cargo check -p wimm-core --all-targets --target x86_64-pc-windows-msvc
```

### 7. Connect read-only MCP in Herdr (or any MCP client)

Configure your Windows agent to read the synced personal document directly at
`C:\Users\<User>\WimmData\<personal-doc>.md` and launch `wimm.exe mcp` in
read-only mode:

- **Command:** `C:\Users\<User>\Projects\wimm-core\Rust\target\release\wimm.exe`
- **Arguments:** `mcp`
- **Environment:**
  - `WIMM_BASE_DIR=C:\Users\<User>\WimmData`
  - `WIMM_MCP_TOOLS=search_notes,recent_notes,get_note`

Restricting `WIMM_MCP_TOOLS` omits `create_note` so the mirror stays strictly
one-way and read-only.

To let the agent read the personal document by section and search instead of
as one file, add the document tools to the list:
`document_outline,document_section,document_find,document_blocks,document_open_items`.
They are read-only and take no path. In a library with the `.wimm-outbox`
marker they read the one `.md` file beside `Recordings/`; anywhere else set
`WIMM_DOCUMENT=C:\Users\<User>\WimmData\<personal-doc>.md`.

### 8. Optional agent writes through Outbox (rclone, macOS importer)

Build the current `wimm-cli` on both hosts. On Windows, enable routing for
this library before granting MCP write access. Keep the marker in place.

```powershell
$env:WIMM_BASE_DIR = "$HOME\WimmData"
New-Item -ItemType Directory -Force "$env:WIMM_BASE_DIR\Outbox"
New-Item -ItemType File -Force "$env:WIMM_BASE_DIR\.wimm-outbox"
$env:WIMM_MCP_TOOLS = "search_notes,recent_notes,get_note,create_note"
wimm notes create --title "Summary" --file summary.md
wimm notes outbox
```

Persist the tool list in the MCP client's environment and restart that server.
An absolute `WIMM_OUTBOX_DIR` overrides the marker for all libraries used
by that process. The sync script expects the remote directory named `Outbox`
beside `Recordings`. Keep queued UUID JSON files immutable. Search, recent and
get include pending notes by the same path-based ID used after delivery.

On Mac set `WIMM_PULL_BIN` in the relevant LaunchAgent's EnvironmentVariables
to the absolute path of the new binary and reload the agent. The script pulls
a snapshot, runs `wimm --library "$WIMM_LIBRARY" notes import-outbox --dir DIR`
and moves acknowledged files to `Sent` only after a successful mirror sync.
Dry runs skip the pull. Sent contains full text and has no automatic expiry.

Back up `Import/receipts` with the Mac library. Each UUID directory keeps a
SHA-256 digest and any files still awaiting atomic publication. Removing
receipts allows deleted notes to be imported again. Invalid and conflicting
messages stay in Outbox for investigation. Check stderr for `Retaining`.
Use a fresh UUID for a new note. Never edit a delivered message to update Studio.

### 9. Voice notes from Windows

With the marker of step 8 in place, `wimm record` and the HUD record into the
Outbox instead of the library:

```powershell
$env:WIMM_BASE_DIR = "$HOME\WimmData"
wimm devices
wimm record                 # Enter stops; Ogg Opus, 24 kbps mono
wimm hud                    # needs wimm-hud.exe: cargo build --release -p wimm-hud
```

Each note is three files in `Outbox`: `Wimm_<date>_<id>.opus`, its
`.meta.json` and the message `<uuid>.json` (version 2), written last. The
sync script pulls the JSON files first and the `.opus` files second, so every
message in a batch has whole audio beside it; `notes import-outbox` publishes
the audio and the sidecar into `Recordings/` and acknowledges all three names,
which then move to `Sent`. Both hosts need a build with this step: an older
Mac binary rejects version 2 messages and leaves them in the Outbox.

Nothing is transcribed on Windows. Studio's transcript catch-up
(`StudioTranscriptCatchUp`: recordings of the last 14 days without a file run)
runs Parakeet over the imported note; its text reaches the mirror with the
next sync after that.

#### Rebuilding the Windows agent on vic

This machine uses the GNU Rust toolchain with Rust LLD and LLVM dlltool.
Keep the verified dlltool and its runtime DLLs in `target\dlltools`.
Use a separate output directory so a running MCP process can keep its binary.

```powershell
$env:PATH = "$PWD\target\dlltools;$env:PATH"
$env:CARGO_PROFILE_RELEASE_LTO = "false"
$env:CARGO_PROFILE_RELEASE_STRIP = "none"
$env:RUSTFLAGS = "-C linker=rust-lld -C linker-flavor=ld.lld -C link-self-contained=yes"
cargo +stable-x86_64-pc-windows-gnu build --locked --release -p wimm-cli --target-dir target/outbox-lld
```

Check create and search in a temporary marked library before deploying
`target\outbox-lld\release\wimm.exe` to `target\release\wimm.exe`.
Restart existing MCP connections to load the new executable and tool list.

## Verification & Operations

Compare library counts, recent notes, search results, and document hashes
between Mac and Windows:

```powershell
# Windows
C:\Users\<User>\Projects\wimm-core\Rust\target\release\wimm.exe --library C:\Users\<User>\WimmData info
C:\Users\<User>\Projects\wimm-core\Rust\target\release\wimm.exe --library C:\Users\<User>\WimmData notes recent --limit 5
(Get-FileHash C:\Users\<User>\WimmData\<personal-doc>.md -Algorithm SHA256).Hash
```

Check Mac `launchd` sync status and logs:

```bash
launchctl print "gui/$(id -u)/com.wimm.sync-mirror" | grep -E "state|runs|last exit"
tail -n 50 "$HOME/Library/Logs/wimm-sync-mirror.log"
```

If an earlier sync crashed abruptly and left a stale lock directory behind,
remove `/tmp/wimm-sync-mirror.lock` after confirming no `rclone`/`rsync`
process is running.
