# Working on Wimm

Wimm preserves original notes and recalls literal text with citations.
See the [repository map](README.md) for paths.

## Read by task

Read only the guides that apply, before starting that work. Combine rows
for changes spanning multiple areas. Pass the relevant links to the session
that runs the checks.

| If you plan to… | Read first |
| --- | --- |
| Write or run tests, evaluate read tools, check logs | [AGENTS-TESTING.MD](docs/agents/AGENTS-TESTING.MD) |
| Build, integrate branches, commit, push, install or release | [AGENTS-BUILD.MD](docs/agents/AGENTS-BUILD.MD) |
| Change note storage, labels, dates, migration, recall or cache versions | [AGENTS-NOTES.MD](docs/agents/AGENTS-NOTES.MD) |
| Change CloudKit, Trash, iOS launch, extensions or feed sync | [AGENTS-SYNC.MD](docs/agents/AGENTS-SYNC.MD) |
| Change capture, silence, calls, transcripts, voices or TTS | [AGENTS-AUDIO.MD](docs/agents/AGENTS-AUDIO.MD) |
| Change Studio UI, light mode, Алёна or conversations | [AGENTS-STUDIO.MD](docs/agents/AGENTS-STUDIO.MD) |
| Change MCP, phone relay, drafts, Antigravity or Herdr | [AGENTS-ACTIONS.MD](docs/agents/AGENTS-ACTIONS.MD) |
| Change model requests, web search or costs | [AGENTS-MODELS.MD](docs/agents/AGENTS-MODELS.MD) |
| Change passes, packets, marks, document edits or Q/D markers | [AGENTS-SECRETARY.MD](docs/agents/AGENTS-SECRETARY.MD) |

Before changing **read tools** for Алёна or MCP, have the test session run
`wimm-cli eval tools` to capture a baseline.

## Always protect user data

- Use the real library and `_ME` read-only as needed. Writes need a separate
  user decision. Default repairs, audits and backfills to dry runs. Never commit personal
  data or keys. Use invented fixtures. **Never point tests at the real library.**
- Keep one media file per note. Never write `attachments`, trim or permanently
  delete originals, or lose good transcripts on re-runs.
- Write a note's `.meta.json` only through the Rust core: `NoteChange` in Swift,
  `sidecar::lock_existing` or `sidecar::mutate` in Rust. Never read then
  overwrite, or call one writer inside another: the lock is not recursive.
- Trash requires a direct user request in chat and a dry run shown first.
  Use only Rust `wimm notes trash` for notes the user named or a list they
  confirmed. Follow [the Trash procedure](docs/agents/AGENTS-SYNC.MD) before running it.
- In private mode refuse cloud model requests, MCP reads and secretary runs.
  Use `LLMTransport`, `PrivateMode.checkCloudEgress` for other cloud paths
  and `PrivateMode.refuseCloudAudio` for cloud audio. No masked bypass.
- Paid experiments require explicit approval. Drafts never authorize execution.

## Work across sessions

- The editor makes all edits. Delegate tests, builds, branch integration,
  commits, pushes, installs and deploys together to a separate junior session
  (Codex Terra or Sol, Claude Code Sonnet, Antigravity Hydrogen). A main
  Claude Code session already on Sonnet runs them itself. Include only
  requested or necessary operations. Test first. On failure stop and return
  to the editor for fixes. Instruction-only edits need no app build.
- “App” means iOS, delivered via TestFlight. Update Studio only by name.
  Never run Studio with the old Mac app or two modes simultaneously.

## Shared code and scope

- Resolve library paths through `StoragePaths`.
- Put portable logic in Rust (`Rust/crates/wimm-core`), shared Swift in `WimmDomain`
  and `WimmInfrastructure`. Keep infrastructure iOS-safe. Gate `Process` and CLI/agent
  runners to macOS and fail closed. Avoid `@_exported import WimmDomain`.
- Keep search a rebuild-free linear scan. Require measured evidence before
  introducing FTS, a graph, fact/entity layer or merge engine. Keep Projects,
  multi-agent personas, Chat, generated Wiki, `MemoryItem`, `OpenLoop` (except
  D markers), embeddings/vector search and the old Mac app retired unless
  the user reopens the decision.
- Skills live in `.agents/skills/`. Keep `note-ideas` and `idea-review`
  identical to their copies in `.claude/skills/`.
- Keep shared rules here, subsystem rules in the linked guides, and decision
  history and measurements in `docs/`. Update the existing rule in one place.
