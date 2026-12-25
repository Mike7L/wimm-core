# Secretary passes and the document

## Running a pass

- Use the workspace's `secretary/README.md`, `protocol/*.md` and `SOUL.md`
  for policy and voice. Use Pandoc `^[…]` for asides. Refuse private mode.
  Lock `secretary/runs/.lock` per workspace and back up the document first.
  Limit edits to workspace `docs/` and `secretary/`.
- Start Claude with the prompt on stdin (`--allowedTools` is variadic).
  Allow only `Edit(path)` for edits. Never grant `Write(path)` or `Skill`.
  Use the standalone CLI outside the app bundle.
- Wimm owns `prepare` → `read` → `apply`. Fix bookkeeping in Wimm. The
  secretary reads `read_order` pages (`export/packet-NNN.md`), never parses
  `input.json`. Conversational preparation defaults to 64 KB.
- Only Rust prepares, reads, applies and stores a file session (`src/session.rs`,
  `src/session/`, `src/session_store.rs`). `SecretaryPacketFiles` asks it. Sessions of older builds must still open: a field that this version
  does not know is kept.
- Session JSON may be a manifest. Use `SecretaryPacketFiles.sessionSnapshot`. Keep `SecretaryFileSessions` with
  `SecretarySessionArchive/objects.sqlite3`. Use `wimm-cli secretary snapshot`
  for standalone audits.

- Only Rust leads a conversation about a packet, in a pass or a session
  (`src/conversation.rs`, `src/conversation/`): prompts, request bodies, arguments,
  reading the answer, cost, budget, rounds, records. It names an attempt; Swift
  carries it out (`SecretaryAsk`, `SecretaryAttempt`, `SecretaryProgram`): URL
  session, API key, process, stop button. Never add a second reader or price in Swift.
- A pass is always a packet, by Claude Code or Codex on the Mac and `claude-api` on the
  iPhone. Only comments are answered by an agent with tools (`src/conversation/comments.rs`).
- What Swift did is recorded in `tests/swift_passes.json`, `tests/swift_comments.json` and
  `tests/swift_session.json`; `tests/pass_checks.rs` holds what no recording reaches.

## Evidence and receipts

- Haiku, format 2 only. No diff apply. Record every paid attempt and preserve
  unknown usage as unknown. Keep complete versioned sources. No regex,
  omission, summary, confidence or L0–L5 filtering. Report oversize sources
  in `blocked_sources` without truncation. A labeled head/tail preview may
  yield only `noise` with “partial view”.
- The host validates and applies `packet-N/input.json`. The model gets the text
  form (`input.txt`, `src/conversation/packet_text.rs`), which drops `[[Wimm_…]]` links and fallback copies with
  under 20% new words. Mask key-like strings in `export/`.
- Only complete verified receipts and `reviewed_sources` authorize marks and
  pass boundaries. Never re-mark backlog from current files. Apply
  `user_exclusion` per exact source. Held and punctuation-only notes cannot
  pin the boundary. Applied/noise re-runs with only punctuation changes stay
  settled (`Fingerprint::wording`, `src/fingerprint.rs`).
- Only Rust chooses what a pass is offered and counts what waits (`src/prepare.rs`,
  `src/waiting.rs`, `Mark::needs_pass`, `Holds`). Both use one rule: a note that one
  counts and the other does not is skipped or holds the boundary for good.
- What no answer could be written to is refused before a model is paid
  (`src/prepare.rs`): a document, queue or change log that is not UTF-8, `batches`
  that is no list. A note whose mark and registry row disagree goes to
  `blocked_sources`, named on every pass.
- A pass needs a `RustCore` on the library its marks belong to. There is no fallback.
- Only Rust writes a packet's reply (`src/apply.rs`) and repairs without a pass
  (`src/reconcile.rs`, `number_document`). The caller holds the run lock and names
  its run. Everything is made in memory first: a refusal has written nothing, and
  what a disk error stopped half way is in `stopped` and `written`. The boundary
  moves only without findings, to the start of the pass or the oldest note that
  still waits. A queue that could not be counted is a finding, never an empty queue.
- Only Rust sets, releases and undoes holds (`src/holds.rs`). The run lock is one
  file for both languages (`SecretaryRunLock`, `src/workspace.rs`). Only Rust writes
  registry rows (`src/registry_edit.rs`).
- Treat imported agent chats (`src/sessions.rs`) as notes. A journal rewritten within
  an hour waits but still counts as pending (`is_growing_journal`). Never import
  scripted runs under `secretary/runs/` or logs whose first user message is
  a single JSON object (`is_scripted`).

## Document changes

- Leave «Редакция» and «Последняя известная картина» untouched during passes.
  Edit «Редакция» separately without sources or new `[S…]` markers.
  After accepted edits Wimm requests whole status lines (`**Состояние на …**`,
  `**Итог…**`) separately for touched topics and dates them by newest cited
  source. The secretary never patches these lines.
- Questions live only in `secretary/review_queue.md`. Place `**[Q58]**` beside
  a paragraph. Include marked questions with their block or when a source
  names the number. Always include unmarked ones subject to the queue limit.
  `packet::questions` (`src/packet.rs`) cuts and counts overflow in that order
  without failing, for the packet and after a reading round.
  Keep `src/document_changes/questions.rs` and web `parseQuestions` aligned on
  option sublists. A tap creates a «По Q… — …» note without queue edits or model calls.
- Open matters with `**[D]**` in secretary edits. Close via `closed_items`
  with a source. `src/open_items.rs` assigns and removes `**[D12]**` markers and
  keeps closed numbers under «Закрытые дела» in the queue.
  Never infer matters, deadlines or closure by text, date or age.
- Keep `comparable` in `src/document_changes.rs` and on the web aligned. Neither Q nor D
  placement counts as text change. Strip D markers in
  `DocumentFeed.readingMarkdown` too.

## iPhone

[Phone passes](../Secretary_On_iPhone.md) default off (`IOSSecretarySettings`).
One tap in «Лента» authorizes one foreground packet. Refuse during recording,
in private mode or with pending Mac comment threads. The request uses
the owner's paid `AnthropicKey`, never a Claude Code subscription.

Work on `SecretaryPhoneWorkspace` (`wimm-secretary-workspace`). Return
`wimm-secretary-result` with only the marks the phone set, never its boundary.
Only Rust packs, installs and keeps the copy (`src/workspace_transfer.rs`,
`src/phone_copy.rs`); Swift carries the archives (`SecretaryWorkspaceSync`).
The Mac backs up before installing. An install requires document,
registry and queue to match the phone's base or its own chain. On divergence
write nothing, refresh from Mac and never merge the two texts. See
[feed snapshots](AGENTS-SYNC.MD).
