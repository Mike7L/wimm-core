# ADR 002: Rust writes to the library

Status: **accepted** by the user on 2026-12-22.
[ADR 001](adr-001-shared-rust-core.md) moved reading only. This one covers stage 6 of the [migration plan](migration-plan.md), the secretary's marks
and the pass boundary, and names what the later write stages need first.

## Where things stand

- Rust already writes sidecars in shipped programs, only for notes it creates
  itself: the recorder, note identity, Markdown notes, live text and the outbox
  import. It writes no marks, no pass boundary and no queue.
- `AgentState/marks.json` holds the marks and the boundary under one lock,
  `.marks.lock`. Whoever cannot take it does not write. Sidecars have other
  locks, in the user's temp folder.
- Swift reads marks into fixed structures and writes them back, so it drops
  every field it does not know.
- Studio, the secretary, sync and several agent servers write marks at the same
  time today. Agents use the Swift `wimm-cli`, which does not link Rust.
- The builds of Studio and `wimm-cli` installed on 2026-12-22 are older than
  commit `cab9e30`. They still take a marks file they cannot read for an empty
  one and write that back.

## Decision

1. Rust gets a writer for `marks.json` equal to Swift's: the same lock, the same
   refusal, the same meaning of the result. The bytes may differ. No reader of
   this file was found that compares them.
2. Its only user is the Rust MCP server with `mark_notes` and
   `set_pass_boundary`. Until stage 7 the server lists and runs these two only
   when `WIMM_MCP_TOOLS` names them. Studio, the secretary and sync keep their
   Swift writers until their own stages, and there is no Swift binding.
3. The format is frozen while any Swift writer exists: no new field, no new
   status. Going back therefore needs no conversion.
4. Before the first write to the real library, Studio and `wimm-cli` are
   installed with `cab9e30` or later and older agent servers are ended. The user
   agrees to that write separately, and `AgentState` is copied just before.

## Rules for the writer

- Take `.marks.lock` or fail. Read, change and replace the file under it, by
  rename: Swift's cache relies on that, and no reader sees half a file. It does
  not use `sidecar::mutate`, which has other locks and goes on without them.
- A file that is there but cannot be understood is an error, and its bytes stay.
- Change the parsed JSON, not Rust's reading structures. `Mark` lacks
  `sidecarSHA256` and `Pass` lacks `cursor`, so writing them back would erase the
  hash from every mark.
- Find a mark by its file name in either Unicode spelling and keep the stored
  spelling. A new mark takes the name as the folder lists it.
- Dates have whole seconds and end in `Z`. A fraction makes the file unreadable
  for Swift.
- Do not write when nothing changed. Keep the mode of the file.
- A mark needs exactly one matching note whose file exists. The fingerprint and
  the hash come from one read of the disk at that moment, not from the index.
- On a mirror every write is refused before the lock. A library without an
  `AgentState` folder counts as one. The server never creates that folder and
  says so. Who creates it in a new library is settled in stage 7.
- Limits, checks and answers are Swift's. The wording of the refusals for private
  mode, a disabled tool and a date that cannot be read stays Rust's. The two
  judge some unusual date forms differently (`2026/12/05`, a space before a time
  with a zone), and an `as_of` that is not text is an error in Rust.

A write killed before the rename leaves the old file whole, and the system
releases the lock. A hidden temporary copy can stay beside the file, as with
Swift, and may be deleted. After a power cut the last change may be missing although the
agent was told it was stored. That is the same as today and is accepted.

## Done when

1. Swift and Rust, as two programs, set different marks and the boundary in one
   invented library at the same time, and none is lost.
2. The same holds when either is killed while it holds the lock or, in a loop, at
   random moments: the file is the old or the new one, and the next writer goes
   on.
3. Both refuse each damaged file in the frozen list, and its bytes stay.
4. After a Rust write Swift reads what it would read after its own write,
   `sidecarSHA256` and `cursor` included.
5. The two tools give Swift's frozen answers with a fixed clock and time zone.
6. Rust changes no marks file on a mirror, without the lock, and for a note that
   is missing, ambiguous or without its file. A mark stored under the
   other spelling of a name is replaced, not doubled.
7. Without `WIMM_MCP_TOOLS` the two tools are neither listed nor run.

The two-program test runs in `scripts/check-recall.sh` on the Mac, CI checks the
frozen parts. No test touches the real library.

## Not changed by this

Faults of today that moving to Rust neither repairs nor makes worse:

- The secretary, split notes, moved marks and marks from the iPhone overwrite a
  mark that was set after they read the file. The secretary writes its document
  before the marks, so withholding a mark there would make that pass and later
  ones fail. The iPhone sends only its new marks, not the ones it started from.
  This needs its own Swift change.
- The boundary is replaced without a comparison. `set_pass_boundary` accepts any
  date, also one in the future or past a note that is still pending.
- `mark_notes` marks the note as it is at that moment, not as the agent read it.

## Needed before later stages

**Stage 7, the retranscription queue**

- A queue file that cannot be read is an error in Swift since 2026-12-22, as for
  marks. Older programs take it for an empty one, and the next request erases it.
  The repair must be installed everywhere before Rust writes the queue.
- The Rust server asks `wimm-cli mcp-helper` for Studio's default model and
  starts the Swift worker (`wimm-cli transcript drain-queue`), always with its own
  library in `WIMM_BASE_DIR`.
- It adds requests under the lock `.retranscription-queue.lock` and keeps fields
  it does not know. In private mode it takes only the model on the Mac, as Swift.

**Stage 8, changes to existing notes**

- Both hash a sidecar's path in Apple's spelling (`й` as two characters), Rust
  through CoreFoundation. Hashed as given, a composed letter in the name or a folder
  above it usually gave them different locks, and in a test fields were lost. One
  table of paths is tested on both sides.
- Only a sidecar of zero bytes counts as empty, and its mode is kept.
- A nested object is read and changed inside the lock. A result computed earlier
  is merged into it.
- Replaced transcripts move to `previousRuns`. A history that cannot be read is
  refused, not shortened.
- Do not write when nothing changed. Each write uploads the sidecar, shows the
  note as changed, and makes the secretary read it again, because read receipts
  hold a hash of its bytes. `60` and `60.0` are the same value.
- A change to an existing note is refused without the lock. A note the program is
  just creating is still saved.
- Errors reach the caller, in Swift too.
- The iPhone app and its extensions probably have separate lock folders. That is
  accepted: an extension writes only sidecars of notes it is making, and
  `note_edit` runs only in the app.
- To be answered: the lock for moves to and from Trash, a lock on Windows, and the short moments
  during an upload or install in which sync misses a write.
- `scripts/backfill_file_extension.py` writes sidecars without a lock. It goes,
  together with step 2 of [the mirror guide](windows-mirror.md).

**Separately, the date of a rewritten note**

A note without a date in its name takes the creation time of its file. Replacing
the file resets that time. Rust then uses an earlier `createdAt` from the
sidecar, Swift does not and shows 6 text notes on the Mac 292 days too late. This
is about reading, does not block stage 6 and gets its own decision. That decision
must cover the caches, the sync manifest, the iPhone editor, and `createdAt`,
which Swift's metadata audit deletes as superfluous.
