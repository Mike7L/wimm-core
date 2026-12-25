# Secretary on the iPhone

User's decision 2026-12-03: the phone runs secretary passes itself, through a
paid API (first: the Claude API), without waiting for the Mac. This is step 5
of [Vision_Document_iPhone_Mac_2026-11-02.md](Vision_Document_iPhone_Mac_2026-11-02.md),
built without the role lease of step 4: the Mac stays the home of the
workspace, and a version check replaces the lease.

Status: built and covered by tests on invented data. Not yet run on a real
phone or against the real workspace, and no paid request has been sent.

## What the user sees

- Settings → «Секретарь»: the switch (off by default), the model (Haiku 5.5
  by default, Sonnet 5.5, Opus 5.5), the dollar ceiling of one pass and the
  Anthropic API key.
- «Лента»: a card with how many notes wait, the button «Запустить проход»
  with an upper cost estimate, and the outcome of the last pass.
- One tap is one packet. Nothing starts a pass by itself.
- After a pass the phone shows its own, newer document and questions until
  the Mac has installed the pass.

## How a pass runs

A packet pass needs the whole workspace on disk: the document, the source
registry, the question queue, the packet policy and the marks. So the same
packet code runs on the phone over a copy of those files.

1. **Mac → phone.** Studio packs the workspace into one archive
   (`src/workspace_transfer.rs`) and publishes it as the CloudKit record
   `wimm-secretary-workspace` whenever one of the files changed. The archive
   holds the document, `<document>.sources.json`, `people.json`,
   `secretary/review_queue.md`, `secretary/protocol/packet.md` and
   `packet-edits.md`, `AgentState/marks.json`, `config/model_prices.json`
   and the count of open comment threads. Nothing is published while a run
   holds the workspace lock.
2. **The copy.** The phone unpacks it into `<library>/SecretaryWorkspace/`
   (`src/phone_copy.rs`), with `recordings` linked to the phone's
   own notes folder, and replaces its marks with the Mac's.
3. **The pass.** `SecretaryPhoneWorkspace.runPass` prepares a packet from the
   phone's library (128 KB of sources by default), sends it once to the Messages
   API (a second time only when the reply asks for document sections), and the
   Rust core, which leads the conversation (`src/conversation/session.rs`),
   validates and applies the reply exactly as on the Mac: backup, edits,
   registry, marks.
4. **Phone → Mac.** The phone publishes `wimm-secretary-result`: the final
   document, registry and queue, the marks it set, and the small report files
   of each run. Studio installs it (`src/workspace_transfer.rs`) under the
   run lock, after a backup of the document and a snapshot of the registry in
   `secretary/runs/phone-install-<id>/`.

## Versions instead of a lease

A workspace version (`Texts::version`) is the hashes of the
document, the registry and the queue. The phone remembers the Mac version it
started from (`base`) and the version after each of its own passes (`chain`).

- The Mac installs a result only while its own version is the phone's base or
  one of the versions of the chain. Text is never merged.
- When the Mac's files changed by themselves (its own pass, a hand edit), the
  result is refused and nothing is written. The phone then takes the Mac's
  archive, drops its own passes (the dropped document stays in the copy's
  `docs/.backups/`) and says so on the card. The notes of those passes wait
  again; the money spent on them is lost.
- Several passes before the Mac wakes travel as one result. A Mac that
  installed the first of them still takes the rest, because the version it
  holds is in the chain.
- While the phone holds passes the Mac has not installed, it keeps its copy
  and ignores newer archives from the Mac that leave the three files as they
  were (new marks, a policy edit).

## Rules

- Only the tap starts a pass. No background or scheduled passes.
- Private mode refuses the pass (`LLMTransport` and the packet code both).
- A pass is refused while a note is being recorded, and while comment
  threads wait for the secretary on the Mac (the Mac's own rule for packets).
- The phone's pass boundary never travels to the Mac: the phone's library is
  not the Mac's, and a boundary computed there could hide a note only the Mac
  holds. Only the marks the phone set travel.
- Marks that cannot be read stop the exchange, never count as empty. The Mac
  sends no workspace and installs no result until its `marks.json` is back.
  A phone without unsent passes takes the Mac's copy again. One with unsent
  passes keeps them until the Mac's files move on.
- A `state.json` on the phone that cannot be read may hide unsent passes. The
  phone backs its document up, sets the file aside, takes the Mac's copy and
  says so on the card.
- An install that was cut off is finished or taken back at the next sync: its record in
  `phone-install-<id>/` says how far it came. A pass on the phone that was cut off is
  taken back from the files kept before it, and counts as dropped.
- A copy that does not match its last pass is never sent. The Mac's next archive
  replaces it, after a backup.
- The price of a pass comes from the Mac's price table. A model without a row
  has an unknown cost, and an unknown estimate never refuses a request.
- The workspace is unpacked only while the app is in front.

## Known limits

- The registry is large (27 MB on the real workspace, a few MB packed); the
  phone parses it whole. Memory on a real phone is not measured yet.
- A pass wants the app open: iOS gives only a short grace after it leaves the
  screen, and a request cut off there is paid for and lost.
- The Mac learns of the phone's unfinished and skipped sources from the run
  reports it installs, but the phone does not get the Mac's: a source the
  Mac's secretary left unfinished may be offered once more on the phone.
- A note whose transcript differs between the devices (each ran its own
  recognition) can look changed to the other device and be offered again.
- One phone. Two phones would overwrite each other's result record.
- Imported agent chat logs and other notes that exist only on the Mac wait
  for a pass on the Mac.

## On the Mac without a phone

`wimm-cli secretary claude-api RUN [--model ID] [--effort low|medium|high]
[--budget USD] [--send] [--apply]` runs a prepared packet through the same
executor. Without `--send` it only previews.

## Code

- `src/conversation/session.rs`, `reader.rs`: the request body, the stream, the cost.
- `WimmSecretary/SecretaryAsk.swift`: the connection, the key and the stop button.
- `src/workspace_archive.rs`: the archive. `src/workspace_transfer.rs`: what the Mac
  sends and installs. `src/phone_copy.rs`: the phone's copy, its passes and its result.
- `WimmSecretary/SecretaryWorkspaceSync.swift`: CloudKit and the timing.
  `SecretaryPhoneWorkspace.swift`: the screen's questions.
- `Sources/WimmiOS/IOSSecretary.swift`: settings, the card, the model.
- Tests: `SecretaryAskTests`, `SecretaryPhoneWorkspaceTests` (the whole way between two
  libraries), and the unit tests of the three Rust files.
