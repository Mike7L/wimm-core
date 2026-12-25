# Studio and Алёна

## Launch and UI

- Light and full share one bundle. Switch by relaunch through `switchMode`,
  never during capture. Store `StudioLaunchMode` in `WimmStudio.launchMode`
  defaults. Arguments break `make_studio.sh` process discovery.
- Light runs HUD, capture, hotkeys, quick notes, catch-ups and sync. No
  SwiftUI scene, document window, voices or Алёна. Use `loadedVik` on
  shared paths so lazy `vik` never initializes. Phone drafts wait in notes.
- Use plain `var` on `@Observable` models. Avoid `@Published` and
  `objectWillChange`. Set `NSHostingController.sizingOptions = []`
  and disable `isMovableByWindowBackground` on resize targets. Snapshot lists
  only in a real `NSWindow`. Set `isReleasedWhenClosed = false` on test
  windows you close. Copy the shared `NSTextView.menu(for:)` before insertion.
- «Ангел и Демон» (⌘⇧D) streams its own Gemini exchange through `LLMTransport`.
  «Друг» uses `friend.md` and the `wimm-conversation` skill's `wait_answer.sh`.
  [«Закрытые глаза»](../Studio_Eyes_Closed.md) sends only that session,
  excluding dossier and document. Use short non-leading questions and keep
  answers as ordinary voice notes without model summaries.

## When Алёна may listen (`VikAssistant`)

Put rules on what she hears, is told, reads, says and logs into Rust
(`src/alena/`). Swift keeps the microphone, voice, connection and what an action
does. Refuse in private mode. During live capture address her as «Алёна» with
optional «Эй». Use the existing silence event. Close and save before speaking,
wait for a successful final live receipt with timeout and cancellation, and
resume only the unchanged capture lease. Explicit commands revoke old work
before opening the microphone.

| Trigger | Limit |
| --- | --- |
| Reply asking the user a question or making a direct offer (`asks` of the core's `done`) | `adoptAnswer` takes the entire first note with speech within 120 s, once, without the name. Never after a check-in. Standby still needs the name. |
| Speech interrupting playback in headphones | Stop playback and address only the interrupting note. Owner-only mode requires an actual match. Short listening cues stay local and never submit a turn. |
| `listensWithoutRecording` (off by default) | `setWakeStandby` stays `.idle`. Use only a built-in Mac microphone and on-device Parakeet. No persistence, logs or transmission before the name. Disable in private mode and during replies without headphones. |
| Wake name in standby | Open one note from pre-roll (`openedByWake`). End on silence, Send or 120 s. Leave capture off after the reply. Never retain standby audio or text separately. |
| Siri shortcut, `captureCommand` action `alyona` | `listenForQuestion` opens one addressed note (`addressedFile`) or rolls an active recording. All speech is the question. The shortcut itself makes no model call. |

Outside addressed turns never forward ordinary notes individually to a model.
Handle fixed phrases locally, including code drafts and secretary offers.

## Typed and spoken questions

- Keep commands and action tools (`src/alena/actions.rs`) identical. Only
  `offer_secretary_pass`, `open_code_draft`, `finish_recording`,
  `delegate_task` and the work-session pair below are allowed. No file edits
  or shell tools. Follow the [task start rules](AGENTS-ACTIONS.MD) for all
  drafts.
- `VikSecretaryOffer` offers once per full packet
  (`SecretaryPassScan.pendingBytes` ≥ packet size). The offer tool shows
  «Запустить» / «Не сейчас». Start only on «Запустить», yes to the offer or
  «запусти секретаря». `finish_recording` leaves the microphone off.
- For both input modes the core attaches up to five exchanges from the past
  day (`src/alena/log.rs`). Exclude check-ins and avoid duplicating the
  current session. No `my_recent_replies` or wider history without a new
  decision. Alyona reads notes only [through Rust](../Studio_Rust_Search.md):
  a failed read answers `error:` and she says so. Without the core she answers
  nothing.
- In `VikPanel`, typed text replaces the current note. Never attach the feed.
  `typingStarted` can prefetch local reads for 60 s without model calls.
  `ask(text:)` owns no capture and may only stop recording on explicit
  «закончи запись». Open a code draft without a source. Log
  `Источник: текст` and show only today's replies in the feed.
- For document edits explain that a spoken note reaches the next secretary
  pass. A typed request creates no note and cannot reach that pass. Never
  edit the document directly.
- Typed and unsolicited replies may speak only while `userIsQuiet` (mic
  off, or headphones with ≥5 s quiet). Otherwise show text only.

## «Работаем вместе»

`start_work_session` and `finish_work_session` control one named task. Keep
`VikWorkSession` in memory and end it in private mode. Attach the session's
ordinary notes and replies to typed and spoken questions. After five minutes
without speech `VikWorkPace` may call the model once for a check-in, allowing
a one-word silent result. End after three unanswered check-ins. Check-ins
never take capture, pause recording, invoke commands or receive action tools.
