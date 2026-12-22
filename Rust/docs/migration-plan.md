# Moving the shared core to Rust: order of work

Written 2026-12-22. [ADR 001](adr-001-shared-rust-core.md) decides what moves
and authorizes reads only. This file gives the order. Everything portable
moves to Rust. Swift keeps the interface, CloudKit, audio, Core ML, Vision,
Keychain, HealthKit, location and the app extension shells.

| # | Stage | Done when |
|---|---|---|
| 1 | **Same notes in both readers.** Canceled notes, file types, one file per recording, speech state, duration, order | The parity fixtures agree and every remaining difference is listed in ADR 001. On the iPhone `--search-check compare` finds no difference beyond that list |
| 2 | **Alyona reads through Rust only.** One small ABI (`open`, `call`, `free`, `close` with JSON operations and an error answer) replaces the eight functions. Tool eval runs on the Rust reader | Eval is no worse than the Swift baseline, and one Studio and one TestFlight build ran without the fallback. The simulator has the library too, or reports its absence. Then the Swift fallback goes |
| 3 | **Personal document reading** for Studio, the iPhone app and CLI | All five document tools have fixtures, including error texts and block IDs |
| 4 | **Evidence reading.** `get_note` as the secretary sees it, fingerprints, changed notes, marks | Golden bytes match |
| 5 | **Other read-only pieces**, and deletion of unused Swift instead of porting it | Each command has fixtures and its Swift version is gone |
| 6 | **ADR for writes**, then one Rust writer equal to `FileStore.mutateSidecar`. First users: agent marks, pass boundaries, queue files | Accepted by the user. Swift and Rust writing one file at the same time lose no field |
| 7 | **MCP server is the Rust program** | `SecretaryCLICheck` reports nothing missing |
| 8 | **iPhone extensions** with the phone relay's reading tools, then **note writes**, one operation at a time | Fixtures both ways, crash and concurrency tests on disposable libraries |
| 9 | **Model requests** through one transport | Recorded streams replay identically. Private mode refuses before a connection opens |
| 10 | **Secretary** | The same plan, packet and patch as Swift on invented workspaces |
| 11 | **Sync engine with Trash and restore.** The ledger never has two writers | The same change sequences give the same ledger and files. A two-device check passes |
| 12 | **One assistant engine** for Studio and iPhone, then the remaining CLI | Swift holds only the native parts above |

## Where stage 3 stands

Rust already has the five document tools and serves them over MCP. The frozen
fixtures cover all five with block IDs and error texts
(`tests/swift_document.json`). Calls where Rust answers differently are listed
with its exact answer in `tests/document_differences.json`.

## Where stage 4 stands

- Done: Swift treats an unreadable `marks.json` as an error, and Rust reads one
  note as Swift does (`src/evidence.rs`), over MCP and in the CLI.
- Left, before stage 6: note fingerprints (`swift_evidence.json` already holds
  Swift's), then reading marks, `changed_notes` and `marked_notes`.

## Constraints found while planning

- The notification and share extensions read and write notes in Swift and do
  not link Rust. Until stage 8 gives them Rust, keep `VoiceNoteSearch`,
  `VoiceDocumentSearch`, `SecretaryDocumentReader`, `RecallCacheCoding` and
  the cache writer. The notification extension has a 24 MB memory limit.
- `MCPRecallServer.swift` also serves the Swift secretary, Alyona's note
  rendering, `AgentInbox`, `VoiceNoteSearch`, the document tool types and tool
  eval. Stage 7 can remove its stdio loop. The file goes with its last user.
- The attachment-split migrations are live code: sync runs them on every
  installed note and the iPhone at launch. They stay until stage 11.
- Stage 7 also needs `secretary_review_document` and the capability markers
  `SecretaryCLICheck` asks for. The Rust server opens its own library by
  default, so `wimm-cli mcp` must pass the Swift library path.
- Moving a note to Trash also queues a tombstone in the sync ledger. That is
  why Trash moves with sync and not with the other note writes.
- A `marks.json` that exists but cannot be read is an error, never "no
  marks": Swift refuses every write, merge and pass on it
  (`AgentMarkStore.Unreadable`). Rust must do the same from its first reader.
- Private mode is off by default in Rust outside Apple systems
  (`WIMM_PRIVATE_MODE`). The ABI of stage 2 exists only on Apple systems and
  takes the state with each request. The Rust MCP server in stage 7 needs a
  real switch there.

## Decisions left to the user

- Before stage 6: the ADR for writes, including the date of a note whose file
  was copied and got a new creation date.
- Before stage 5 deletes anything: may the finished Voice Memos import go
  instead of being ported?
- Before stage 12: should Alyona behave the same on the iPhone and in Studio?
