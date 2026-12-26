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
| 6 | **[ADR 002](adr-002-writes.md) for writes**, then a Rust writer for the secretary's marks and the pass boundary | Swift and Rust writing the file at the same time lose no field |
| 7 | **MCP server is the Rust program**, with the retranscription queue | `SecretaryCLICheck` reports nothing missing |
| 8 | **iPhone extensions** with the phone relay's reading tools, then **note writes**, one operation at a time | Fixtures both ways, crash and concurrency tests on disposable libraries |
| 9 | **Model requests** through one transport | Recorded streams replay identically. Private mode refuses before a connection opens |
| 10 | **Secretary** | The same plan, packet and patch as Swift on invented workspaces |
| 11 | **Sync engine with Trash and restore.** The ledger never has two writers | The same change sequences give the same ledger and files. A two-device check passes |
| 12 | **One assistant engine** for Studio and iPhone, their note lists and open note, then the remaining CLI | Swift holds only the native parts above |

## Where stage 3 stands

Rust already has the five document tools and serves them over MCP. The frozen
fixtures cover all five with block IDs and error texts
(`tests/swift_document.json`). Calls where Rust answers differently are listed
with its exact answer in `tests/document_differences.json`.

## Where stage 4 stands

- Done: Swift treats an unreadable `marks.json` as an error, and Rust reads one
  note as Swift does (`src/evidence.rs`), over MCP and in the CLI. Rust makes
  the same note fingerprints and change kinds (`src/fingerprint.rs`).
- Rust reads the secretary's marks (`src/marks.rs`) and serves `changed_notes`
  and `marked_notes`. The stage is complete. Setting marks and pass boundaries
  belongs to stage 6, the retranscription queue to stage 7.

## Where stage 6 stands

- Rust sets marks and the pass boundary (`src/marking.rs`) through its MCP
  server, only when `WIMM_MCP_TOOLS` names the two tools. Swift's frozen answers
  and marks files are in `tests/swift_marks.json`. `scripts/check-recall.sh` runs
  Swift and Rust on one invented library at the same time and kills either.
- Agents write to the real library through Rust since stage 7.

## Where stage 7 stands

- Rust reads the retranscription queue and adds requests to it
  (`src/retranscription.rs`). The Swift worker runs them.
- `get_note_image` finds the pictures of a note in Rust (`src/pictures.rs`).
  Drawing HEIC and PDF stays with Apple's frameworks in Swift:
  `wimm-cli mcp-helper` (`src/helper.rs`). It also names the model of Settings
  and, on each call, the document open in Studio. Without a Swift `wimm-cli`
  the server offers no pictures and no requests, and knows only `WIMM_DOCUMENT`
  and a mirror's document.
- Rust has the page limit (`WIMM_MCP_PAGE_LIMIT`) and writes the receipts of a
  secretary's run (`src/receipts.rs`). It writes them only to the log that the
  run names, never to notes or marks.
- `tools/list` has all that `SecretaryCLICheck` asks for, with
  `secretary_review_document` (`src/review.rs`). No paid run has used it yet.
- The check also runs `comments reply` and `secretary core-check`, so `wimm-cli`
  stays the command. `scripts/make_cli.sh` installs `wimm` beside it, and its
  `mcp` becomes that program (`Sources/WimmCLI/Commands/MCPRustServer.swift`)
  when `wimm mcp --check` agrees. A session that names no tools gets all of
  them. `WIMM_MCP_RUST` names another `wimm`.
- On 2026-12-23 the user closed the stage and the stdio loop of the Swift server
  went. When Rust cannot serve, the session ends and stderr says why.
- On 2026-12-23 the user consented to Rust writing marks, the pass boundary,
  requests and new notes on the real library, for every agent and the
  secretary's runs.
- Before the first request through Rust, every program that writes the queue must
  have the repair of 2026-12-22 (ADR 002). An older Studio could erase it.
- A server started as `wimm mcp` offers writing tools only when they are named.
- After `WIMM_MCP_IDLE_RELEASE_SECONDS` (600) without a request the server drops
  its notes, some 340 MB for the Mac library on 2026-12-23. The next call reads
  them again in about a second.
- Not seen yet: a paid pass of the secretary through Rust.

## Where stage 8 stands

- The iPhone's notification extension answers `search_notes`, `recent_notes` and
  `get_note` through Rust (`src/phone.rs`). The app writes one file,
  `Cache/VoiceSearch/notes-v1.snapshot`. The extension maps it and answers a note
  only while its file and sidecar are the ones it was read from.
- On the iPhone 14 Pro (12,886 notes, a file of 333 MiB, 2026-12-23) a search
  takes 119–141 ms, the first one 330 ms. An update without changes takes 4.7 s in
  the background, and 7 s with five changed notes. Before the update read only the
  names of unchanged notes it took 10–11 s. What is left should be the look at
  some 26,000 files: on the Mac the same update takes 0.14 s.
- There an update and six searches add some 10 MiB to the app's 73–105 MiB. One
  earlier run, beside the work of the app's start and a sync, reached 645 MiB. It
  did not come back, and what took it is not known.
- The extension of the TestFlight build 1.22 answered three searches without a hit
  on 2026-12-23. The first took 80 KiB, the others nothing, with 61 MiB still free
  (`[Relay] free_kib` in its log). These are values before and after a call, not
  the peak. Only a TestFlight build can be measured: the deployed relay accepts
  production push tokens, and a locally signed build has a sandbox one.
- Every changed note writes the whole file again, as the Swift reader did.
- The Swift reader `VoiceNoteSearch` is gone, with `publishForVoiceSearch`. Until
  the app has written the file, the extension asks to open Wimm.
- The extension's four document tools answer through Rust too
  (`src/phone_document.rs`, 2026-12-24), from the copy that the app's sync stores
  in `PersonalDocument/`. On an invented document 254 of 261 answers were equal
  to the Swift reader's byte for byte, and 7 but for the shorter list of
  left-out blocks. `VoiceDocumentSearch` is gone. On the iPhone (1.24, 2026-12-24)
  each of six requests in one extension process, saves and document reads, took
  at most 64 KiB. After the last one 62,206 KiB were still free.
- The extension saves notes and task drafts through Rust too
  (`src/phone_create.rs`, 2026-12-24), with the receipts file of the Swift
  writer. For 92 invented requests both wrote the same note, sidecar and reply,
  each knew the other's receipts, and one finished what the other had begun. They
  refused the same characters in a draft, tried one by one over all of Unicode.
  The comparison also found a flaw of both: of two requests at once the
  one that began first could get the lock last, take the other's receipt for one
  from the future, and save a second note. Rust now accepts either order.
  `VoiceNoteCreate` is gone. Studio asks with
  `phone_drafts` which drafts still wait.
- A file shared to the app becomes a note through Rust too
  (`src/share_import.rs`, 2026-12-24), in the share extension and, for what it
  left behind, in the app. Swift still reads what Apple's frameworks tell about
  the file and sends the note to iCloud. The old and the new importer made the same
  note for 98 invented files in each of four time zones. The sidecar is now written
  once, after the file is claimed, and a file whose sidecar cannot be written
  goes back to the inbox. The old copy `.metadata.json` is no longer made.
- The user's edit of a note's text goes through Rust, in Studio and in the iPhone's
  editor (`src/note_edit.rs`, `NoteEdit.swift`). It changes the card, and the file of a
  typed note only when the editor showed all of it. An edit made from a text that
  is no longer there is refused.
  For 6,480 invented notes, texts and changes made meanwhile, the old
  Swift writer and Rust left the same file and the same card or refused both
  (2026-12-24). Swift and Rust wrote one sidecar at once without losing a change.
- What the user adds in the app itself (a written or pasted text, photos, a scan,
  picked files: `QuickImport.swift`) goes through the same importer. Before, a note
  whose sidecar could not be written stayed without its date, place and card, and a
  text that could not be pasted was reported as pasted. Now the note is there whole
  or the user is told. A photo just taken or a scan then waits in the inbox.
- The other changes to existing notes went with stage 11.

## Where stage 9 stands

Decided 2026-12-24: Rust owns what is said to a model and Swift owns the
connection. For each round of a chat Rust builds the body, reads the
provider's lines, keeps the history, decides on repeats and counts usage. Swift
keeps `URLSession`, the key, the clock, cancellation, the tools and the event
log. A key never crosses the C ABI. A Rust HTTP client would bring TLS into the
extensions and cannot be cancelled through a synchronous ABI, and no program on
Linux or Windows asks a model yet.

- Done: one place that sends (`LLMTransport+Sending.swift`), with private mode
  asked right before each connection. Until then it was asked when a request was
  built: a recording could still go to Google in the second step, or to OpenRouter
  in another form, after private mode had been switched on.
- Done: what both Swift chats did with 102 invented exchanges is frozen
  (`tests/model_streams.json` and `tests/swift_model.json`, recorded at
  `e80549d`). No stream of a real provider is in it.
- Done: both chats go through `src/model.rs` (operations `model_start`,
  `model_feed`, `model_close`); `ModelExchange.swift` is the app's loop around
  them. The frozen exchanges run against Rust alone (`tests/model_parity.rs`,
  which lists three corrected defects) and through the app's loop
  (`RustModelParityTests`). A chat without the core answers with an error.
- Packets went with stage 10, the text of cloud transcription with stage 12. Reading
  text off pictures (`OCRProviders.swift`) still makes its own request in Swift.

## Where stage 10 stands

Rust comes to own every decision over the workspace's text and every file of the
secretary. Swift keeps windows, commands, `URLSession` with the keys, programs it
starts (`claude`, `codex`, `git`) and the event log. All 14,850 lines are one Swift
target used by Studio, `wimm-cli` and the iPhone, so an operation of the C ABI
switches all three at once. `wimm-cli` therefore loads `libwimm_core.dylib`, which
`scripts/make_cli.sh` signs and installs beside it. A missing or old library is an
error: there is no Swift fallback. A hardened program does not load a library
signed with the self-signed `WimmDev`, so that pair is installed without hardening.

There are two kinds of pass, and each needs its own frozen answers: the
dispatcher's packet in memory (Studio, `secretary run`) and the file session
(`secretary prepare`, `apply`). They differ in prompt, checks and boundary.

| # | Slice | Note |
|---|---|---|
| 1 | `wimm-cli` loads the core; `secretary registry` | Done: `src/registry.rs`, Swift's answers in `tests/swift_registry.json` |
| 2 | Swift only: delete dead code, make every order of output fixed | Done: the first response format's tasks and requeue are gone; every record is written with sorted keys; sums that rank blocks add in a fixed order, in Rust too |
| 3 | What waits for a pass | Done: `src/waiting.rs`, Swift's answers in `tests/swift_waiting.json`. It also returns the bytes of text, on which Studio's offer and the price on the iPhone depend. Nothing is kept between scans: on the Mac library (204 notes wait, as Swift counted) the first takes 2.5 s, a repeated one 0.9 s; 13,000 invented notes, all changed since the boundary, take 4.8 s and 48 MiB. Not measured on the iPhone |
| 4 | Registry writer, with `hold`, `release`, `reason`, `undo` | Done: `src/holds.rs`, `src/registry_edit.rs`, `src/workspace.rs`, Swift's answers in `tests/swift_hold.json`. Both languages use one run lock, so a hold waits for no pass and is refused during one. A release moves the boundary before it writes the registry. Swift's writer went with the packets and the two merge commands |
| 5 | Preparing a packet | Done: `src/prepare.rs`, `src/packet.rs`, `src/earlier_passes.rs`, Swift's answers in `tests/swift_packet.json`. Preparation writes nothing, so both kinds of pass call the same operation; the file session stores what it returns. It lists the library itself: `secretary warm` is gone. Unlike Swift, attachments asked for by row are not counted as waiting, since no scan counts them either. `brief`, `replay-gemini` and `benchmark-gemini` were deleted first (2026-12-24, user decision). Not measured on the iPhone |
| 6 | Reading inside a session | Done: `src/session_read.rs`, Swift's answers in `tests/swift_read.json`. The session says what it has and what still fits; Rust reads the document and the registry itself, refuses them once they changed, and answers with the reader's JSON text. Swift keeps the session file, the locks and the exports. Unlike Swift, a note read again keeps its own marks, and where the library shows several files as one note the row's own `note_file` is read, as in preparation. The Swift loader, its fingerprints and its cache on disk are gone. The `read_sections` round of a provider belongs to slice 7. Like Swift, a read does not look at user holds |
| 7 | Checking a reply | Done: `src/reply.rs` (reading it), `src/section_round.rs` (sections it still needs), `src/reply_check.rs`, `src/status_lines.rs`, `src/open_items.rs`, Swift's answers in `tests/swift_reply.json`; `tests/reply_differences.json` holds the 24 of 960 cases that differ on purpose, with Rust's answer. Two operations, `secretary_sections` and `secretary_check`, get the packet with every call and write nothing. Swift sends the requests and keeps the contracts with the model. A dry run still adds sections to the session and saves it |
| 8 | Applying a reply | Done: `src/apply.rs`, `src/reconcile.rs`, `src/citation_links.rs`, `src/review_queue.rs`, Swift's answers in `tests/swift_apply.json` and `tests/swift_reconcile.json`; `tests/apply_differences.json` says what is written otherwise on purpose and why. `secretary_apply` checks the reply once more, makes every file in memory, refuses before the first write, and then writes under the run's lock: backup, registry, document, review queue, change log, marks, boundary. Swift keeps `run.json`, the check that the agent changed nothing else, and the phases of the session. An interrupted apply is refused, not resumed. `reconcile` and `items --settle` go through Rust too. Passes with tools (`--workflow agent`) went with slice 11 |
| 9 | The file session and its store | Done: `src/session.rs`, `src/session/`, `src/session_store.rs`, `src/archive.rs`, `src/packet_page.rs`, `src/masking.rs`, Swift's answers in `tests/swift_session.json` and three sessions that Swift saved in `tests/swift_sessions/`; `tests/session_differences.json` holds what differs on purpose. Rust prepares, reads, applies, stores and exports; Swift asks the models and writes the event line. A session of an older build opens, and a field that Rust does not know is kept. Unlike Swift, an apply that failed before its first write leaves the session prepared, so a paid answer can be applied later; `run.json` is written before the session is saved for the last time; an apply that was killed half way stays refused. Every `wimm-cli secretary` command now needs the library. `SECRETARY_INTERFACE` was 8 then |
| 10 | Conversations with a model | Done: `src/conversation.rs`, `src/conversation/`, what Swift asked, told and wrote in `tests/swift_passes.json` (over 90 passes) and `tests/swift_conversation_parts.json`; `tests/pass_differences.json` holds what differs on purpose, `tests/pass_checks.rs` what no recording reaches. Rust makes the prompt, the request body or the program's arguments, reads the stream, adds up the cost, keeps to the budget, asks again and writes the records; Swift carries out one attempt after another (`ask_start`, `ask_feed`, `ask_close`) and keeps the connection, the key, the process and the stop button. Unlike Swift, an attempt without an answer is on disk before it goes out, and when a second answer fails, what the first one could place is applied. `SECRETARY_INTERFACE` was 9 then |
| 11 | The run around a pass | Done: lock, records, bookkeeping, host queues and boundary with slice 10; the answer to comments in `src/conversation/comments.rs` and `src/review.rs`, what Swift did in `tests/swift_comments.json` (34 runs), with three error texts that differ on purpose in `tests/comments_differences.json`. Every pass is a packet; the pass by an agent with tools was deleted (user decision, 2026-12-25). Swift finds the program, runs it and shows what it is told |
| 12 | The iPhone's copy of the workspace | Done: `src/workspace_archive.rs`, `src/workspace_transfer.rs`, `src/phone_copy.rs`, archives that Swift made in `tests/swift_workspace.json`. Swift carries archives through CloudKit and asks. Unlike Swift, an install or a pass that was cut off is finished or taken back, and a mark set later on the Mac stays. Not run on two devices yet |

## Where stage 11 stands

Sync, Trash and every write of a note's sidecar are in Rust. Swift keeps CloudKit,
the timers and what Apple's frameworks read off a file.

- Sync: `src/sync.rs`, `src/sync/`. Rust finds what changed, keeps the ledger, makes the
  fields of a CloudKit record, chooses what of a downloaded note to install and merges
  the sidecars; Swift sends and fetches records (`SyncCloud.swift`). The extensions leave
  their notes to the app through `src/sync/handoff.rs`.
- The ledger has one writer at a time: `sync/state.lock` is held around each change. The
  format did not change. While another program holds it, a note is neither moved to
  Trash nor brought back.
- Trash and restore: `src/trash.rs`, `src/trash_files.rs`.
- Every other change to a sidecar is one request, `note_change` (`src/note_change.rs`,
  `NoteChange.swift`): transcripts, speakers, texts of pictures and documents, cards,
  what the recorder knows. Whatever text it replaces goes to the earlier ones.
- What Swift did is in `tests/swift_note_change.json` (1,380 changes) and
  `tests/swift_sync_*.json`; the `*_differences.json` beside them say what differs on
  purpose and why.
- The migrations that split old attachments are gone. On 2026-12-25 the Mac library had
  no sidecar with `attachments` and no `Attachments/`, and the iPhone's last logs changed
  nothing, though it still counted parents. An old attachment file stays where it is.
- The Voice Memos import stays (2026-12-25).
- Known and left as in Swift: a full scan gives a note that lost its sidecar a second
  record; after the loss of the whole ledger, an edit that was not yet sent stays
  different on two devices until the next one.
- Not run yet: two devices with one CloudKit database, and a refusal by CloudKit.

## Where stage 12 stands

Алёна, the agents' inbox and queue, the personal document, agent sessions, the
evening journal, note versions, costs, speaker turns, the text of cloud
transcription, the transcript audit, the note lists and the open note are in Rust.
No Swift code lists the library any more. Swift keeps the interface, the
microphone, voices, connections with their keys, file coordination and Apple's
frameworks. There is no Swift fallback: without the core each of these says so.

- Алёна: `src/alena.rs` and `src/alena/`, one for Studio, the iPhone and
  `wimm-cli eval`. Rust decides what counts as an address, a stop or a fixed phrase,
  writes the prompt and the message, runs the reads, keeps the limits, cuts the answer
  into sentences and saves the exchange. Swift: `AlenaEngine.swift`,
  `AlenaWords.swift` and `ModelExchange.swift` in `WimmInfrastructure`,
  `VikAssistant.swift` with the panel, voice and actions in Studio, `IOSAlenaView.swift`
  and `AlenaVoiceIO.swift` on the iPhone. The iPhone now sees the secretary's questions
  and keeps five exchanges of a talk.
- Agents: `src/inbox.rs`, `src/note_lookup.rs`, `src/retranscription.rs`,
  `src/agents_ops.rs`. Swift: `AgentInbox.swift`, `RetranscriptionQueue.swift`, and the
  worker in `NoteRetranscription.swift`.
- The document and its comments: `src/document_blocks.rs`, `src/document_write.rs`,
  `src/comments.rs`, `src/comment_store.rs`, `src/comment_place.rs`,
  `src/document_changes.rs`, `src/document_ops.rs`. Swift: `PersonalDocument.swift`
  and `DocumentComments.swift` hold the file coordinator around each call,
  `StudioInbox.swift` the feed's types and `DocumentNoteWriter.swift` a comment's note.
- Agent sessions, the evening, catch-ups and note versions: `src/sessions.rs`,
  `src/evening.rs`, `src/catch_up.rs`, `src/history.rs`, `src/journals_ops.rs`. Swift:
  `StudioSessionImport.swift`, `EveningModel.swift` and the files beside it,
  `StudioTranscriptCatchUp.swift`, `StudioImageTextCatchUp.swift`,
  `NoteVersionStore.swift`.
- Money, speakers and transcripts: `src/prices.rs`, `src/costs.rs`, `src/stats.rs`,
  `src/speaker_turns.rs`, `src/health.rs`, `src/transcript_audit.rs`,
  `src/cloud_transcript.rs`, `src/money_ops.rs`. Swift:
  `GeminiTranscriptionAdapter.swift` uploads and sends, `LocalSpeakerDiarizer.swift`
  runs the Core ML models, `RecordedSound.swift` measures the sound, and the commands
  `cost`, `stats`, `speakers` and `audit-transcripts` print what Rust says.
- The library: `src/library_view.rs` (the list a window keeps open, with search and
  Trash), `src/view.rs` (one note: its texts, the one shown, its state), `src/view_ops.rs`
  (the operations), `src/lost_media.rs` (`notes lost-to-text`). `phone_drafts` tells which
  drafts wait (`src/phone_create.rs`), `speakers_waiting` which recordings can still be
  split by voice (`src/note_change/speakers.rs`). Swift: `LibraryView.swift` and
  `LibraryNote.swift` ask, `StudioLibraryList.swift` holds the rows of Studio and
  `RecordingListModel.swift` those of the iPhone. The simulator links the core too.
- Studio's list leaves its rows on the disk for the next start (`src/library_view/kept.rs`, 2026-12-26);
  the rules are in `docs/agents/AGENTS-NOTES.MD`. The iPhone's does not. With 13,000 invented notes a release build on the Mac gives
  the newest notes in 99–110 ms and the whole list for 0.8 s of CPU (2026-12-25).
  Those notes were too small. Michael's library (15,000 notes, 166 MB of sidecars, 130 MB of
  typed text) took 7–10 s of CPU, and Studio's list was whole 66 s after a start on a busy
  Mac, because its steps ran one by one at utility priority (2026-12-26). Now only the pieces
  of a text with an unusual character are counted by grapheme, sidecars up to 32 MB are read
  whole on the Mac, and until Studio has the whole list it asks to `hurry`: 1,024 notes at once
  by four threads. The same library on the same busy Mac: 3.6–4.1 s instead of 14.2 s, with
  equal rows. Measure such changes on the real library, read-only.
- What the user notices in the lists: a note without a date in its name has the date that
  Алёна and MCP give it, so some move to another day. Canceled recordings are in no list,
  on the iPhone too. The old folder `~/Applications/Wimm/Recordings` is not read. Studio
  shows live text where it said "failed", and for a note without text the reason in its
  place, which is never pasted. A failed read shows an error or keeps the old list; it
  does not look like an empty library.
- Stays in Swift on purpose: the dry run of `HallucinatedTranscriptClearing` and the word
  count of a retranscription (`storedWordCount`), because `note_view` gives no text after a
  verdict of no speech; the table of kinds (`NoteContent.kind`) and the names of the files
  beside a note (`FileStore`): they decide nothing and are also needed for a file that the
  core has not read.
- What Swift did is in `tests/swift_alena_*.json`, `tests/swift_rest_*.json` and
  `tests/swift_library_*.json`. `tests/alena_differences.json`, `tests/rest_differences.json`
  and `tests/library_differences.json` hold every row that differs on purpose, with the
  reason and Rust's answer. `src/alena/parity.rs`, `src/rest_parity.rs` and
  `src/library_parity.rs` check them.
- Deleted, not ported (2026-12-25): OpenRouter, note analysis by a model with its cards
  and glossary, the Swift reader with its cache and `mcp-build`, and the commands
  `export`, `doctor`, `clean ghosts`, `meta backfill-text`, `audit-silence`, `photos`
  and `transcript retry`.
- `wimm-cli eval tools` asks the core as Алёна does and the program `wimm mcp` as
  agents do. A run after this stage is a new baseline for `mcp`. A call to that program
  has no time limit.
- Known and left: when the core fails, Studio's secretary window and Алёна's queue of
  questions take the document for one outside a workspace. A comment's note is written
  before the comment, so a failure between them leaves the note alone. The evening's
  text is saved a second after the last change, and quitting does not wait for it.
  The dates in a relay request are still parsed in Swift (`PhoneNotes.swift`).
  Nothing uses `TranscriptionPort` and `FileTranscriptionPort` as types.
  A search on the iPhone does not say when it has looked through only a part of the notes.
  If the rest of the library cannot be read after the first answer, the evening can save a
  digest that is too short, until the next successful reading.
- Not in the recordings: `transcript_health`, `transcripts_audit`, `history_keep`,
  `history_record` and `evening_photos`. They have tests of their own.
- Run on the real workspace on 2026-12-25: a pass through Codex (seven notes) and one
  through Claude Code (three notes, $0.14). Document, marks, registry and log were
  written and `secretary check` found both runs consistent. On a copy of the library the
  first scan of the sync queued nothing.
- Not run yet: the switched apps in daily use. Missing are Алёна by voice in Studio
  and on the iPhone, a paid cloud transcription, the evening note on two Macs, the import of real agent logs and
  the inbox hook within its three seconds.
- Not run by hand yet: the lists and the open note on the Mac and the iPhone, and a
  simulator build. Not measured: Studio's memory at launch and at rest, time and memory
  on the iPhone.
- Next: these runs. The library was the last piece of the stage.

## Constraints found while planning

- `SecretaryDocumentReader` stays for `wimm-cli doc` and `secretary items`. The notification
  extension has a 24 MB memory limit.
- The Rust server opens its own library by default, so `wimm-cli mcp` passes the
  Swift library path.
- A `marks.json` that exists but cannot be read is an error, never "no
  marks": Swift refuses every write, merge and pass on it
  (`AgentMarkStore.Unreadable`), and so does Rust.
- Private mode is off by default in Rust outside Apple systems
  (`WIMM_PRIVATE_MODE`). The ABI of stage 2 exists only on Apple systems and
  takes the state with each request. The Rust MCP server reads the switch of
  Studio on the Mac and has only the variable elsewhere.

## Decisions left to the user

- At any time: the date of a note whose file was replaced or copied and got a
  new creation time. Every list now follows the core's rule: the name, else the
  earlier of `createdAt` and the creation time, which counts only when it is not
  later than the last change.
