# Clawdbot / Moltbot / OpenClaw: deep pass on the gaps (state Dec 2026)

Scope: this file only adds to `openclaw_personal_agents.md`. It does not repeat that file. Sources and versions:
- **Dec 2026 state:** the docs shipped in the npm package `openclaw@2026.11.13` (on unpkg, fetched 2026-12-09). URL form: `https://unpkg.com/openclaw@2026.11.13/docs/<path>`. A newer `openclaw@2026.12.5` was published on 2026-12-08 and was not reviewed.
- **Original era:** the docs shipped in the npm package `clawdbot@2026.1.4` (2026-01-04) and `clawdbot@2026.1.24-3` (2026-01-25).
- Vendor/maintainer statements are kept apart from my own inferences.

## 1. The original Clawdbot era (Nov 2025 to Jan 2026) and what changed by Dec 2026

### Takeaway
Clawdbot started as a one-hour hack: a WhatsApp relay ("Warelay") that called the Claude Code CLI with `-p`. It then became a gateway for an embedded "Pi" agent with a hand-edited workspace of Markdown files, plain daily logs, a 30-minute heartbeat, and an elevated mode that was only on/off. Sub-agents could not spawn sub-agents. By Dec 2026 OpenClaw is an enterprise-pitched, foundation-run platform. Memory became a tiered, provenance-gated pipeline. Heartbeat was retired into cron jobs. Exec approvals have five modes. Sub-agents nest up to depth 5. Features are pushed into plugins. The maintainer named these reasons: core overload, a flood of security advisories, prompt-injection risk, and token cost. He did not publish a formal "what I would do differently" retrospective.

### Cited Findings
**Origin, from the maintainer**
- The first prototype connected WhatsApp to Claude Code's CLI. Steinberger: "I built this in one hour"; the message comes in, he calls "the CLI with -p", and the reply goes back to WhatsApp. The name "WA Relay" came from this. He added image support because he prompts with screenshots. — [Lex Fridman #491 transcript](https://lexfridman.com/peter-steinberger-transcript/)
- He built it "with full system access" and "hadn't built sandboxing in yet". He had only prompted the bot to listen to him, then opened it to Discord. — same
- Heartbeat began as a periodic "surprise me" prompt. He agreed it is "just a cron job in the end". — same
- Persona: he told the agent to write its own agents.md and give itself a name. "The agent is allowed to modify the soul if they choose so." "Each session starts fresh … loading context from files." — same
- He prefers CLIs and skills to MCP: "Every MCP would be better as a CLI." — same
- Official lore: Warelay → Clawd/Clawdbot (Clawd dated "Nov 25, 2025 – Jan 27, 2026") → Moltbot after Anthropic's trademark email (27 Jan 2026) → OpenClaw on 30 Jan 2026. Early incident: on 3 Dec 2025 the agent ran `find ~` and shared the directory listing in a group chat. — [docs/start/lore.md](https://unpkg.com/openclaw@2026.11.13/docs/start/lore.md)

**Original design, as documented in Jan 2026**
- npm description of `clawdbot`: "WhatsApp gateway CLI (Baileys web) with Pi RPC agent". 37 versions, from 2026.1.4 (4 Jan) to 2026.1.24-3 (25 Jan). The `openclaw` package was created on 29 Jan 2026. — [npm registry: clawdbot](https://registry.npmjs.org/clawdbot)
- Runtime: "a single embedded agent runtime derived from p-mono". The workspace (default `~/clawd`) is the only cwd. Bootstrap files injected on the first turn: `AGENTS.md` ("operating instructions + 'memory'"), `SOUL.md`, `TOOLS.md`, `BOOTSTRAP.md`, `IDENTITY.md`, `USER.md`. — [clawdbot docs/agent.md](https://unpkg.com/clawdbot@2026.1.4/docs/agent.md)
- Recommended setup: two phones, with a dedicated WhatsApp number for the assistant; always set `whatsapp.allowFrom`; "keep heartbeats disabled until you trust the setup". — [clawdbot docs/clawd.md](https://unpkg.com/clawdbot@2026.1.4/docs/clawd.md)
- Heartbeat v1: default body `HEARTBEAT`; `HEARTBEAT_OK` ack dropped if the rest is ≤ 30 chars (later 300). Example config `every: "30m"`, `target: "last"`. — [clawdbot docs/heartbeat.md](https://unpkg.com/clawdbot@2026.1.4/docs/heartbeat.md)
- Elevated v1: only `/elevated on|off`, gated by `agent.elevated.enabled` plus a per-surface `allowFrom`. There were no exec approvals. — [clawdbot docs/elevated.md](https://unpkg.com/clawdbot@2026.1.4/docs/elevated.md)
- Sub-agents (late Jan 2026): "Avoid nested fan-out: sub-agents cannot spawn sub-agents". The result was announced back to the requester chat. — [clawdbot@2026.1.24-3 docs/tools/subagents.md](https://unpkg.com/clawdbot@2026.1.24-3/docs/tools/subagents.md)
- Memory v1 = one Markdown file per day plus a few stable files. An internal proposal (Jan 2026) called that "excellent for append-only journaling, human editing, git-backed durability" but "weak for high-recall retrieval" and entity-centric questions. It proposed Markdown as source of truth plus a rebuildable SQLite **FTS5** index ("v1 is useful with FTS only; semantic/vector and graphs are optional upgrades"). Daily notes would get a `## Retain` section with typed facts (`W` world, `B` experience, `O(c=…)` opinion with confidence, `@entity`) and curated `bank/` pages. Models named: Letta/MemGPT core plus Hindsight retain/recall/reflect. — [clawdbot docs/research/memory.md](https://unpkg.com/clawdbot@2026.1.4/docs/research/memory.md)

**What changed by Dec 2026, and the stated reasons**
- AI Engineer Europe 2026 talk "State of the Claw" (Steinberger, then at OpenAI). Figures: ~5 months old, ~30,000 commits, ~2,000 contributors, ~30,000 PRs; 1,142 security advisories (~16.6/day), 99 critical, ~469 published. Stated lessons: core was overloaded, so memory, wiki and "Dreaming" moved into replaceable plugins; growth is "an organizational problem before a technical one", hence the foundation; restrict personal agents to their owner, sandbox group-chat agents, mark web/email as untrusted, be careful with small models; an early WhatsApp persona "felt wrong" because replies were too verbose, so tone is tuned per channel; reject unnecessary features. The page summary is AI-generated and "has not had full editorial review". — [ai.engineer talk page](https://www.ai.engineer/talks/zgNvts_2TUE-state-of-the-claw)
- On models: "Don't use Haiku or a local model", because weaker models are easier to prompt-inject. — [Lex Fridman transcript](https://lexfridman.com/peter-steinberger-transcript/)
- Foundation blog post (14 Feb 2026): the project was a "playground project"; it stays open source and moves to a foundation; his next goal is "an agent that even my mum can use". The post has no technical retrospective. — [steipete.me](https://steipete.me/posts/2026/openclaw.md)
- Dec 2026 self-description: stewarded by the OpenClaw Foundation, an independent 501(c)(3), with donors/partners incl. Amazon, Atlassian, GitHub, Microsoft, NVIDIA, OpenAI, Red Hat, Tencent; MIT, no paid tier, signed releases. The pitch is now "trusted Gateway, untrusted execution, policy enforced by code, versioned state". The project compares itself with Hermes (whose SECURITY.md says the OS is the only boundary against an adversarial LLM). 647 repository advisories as of 27 Aug 2026. "What we do not claim": **"Sandboxing and exec approvals are off by default. Default OpenClaw is a trusted single-operator assistant"**; "Promoted memories have no time-based retention bound". — [docs/start/why-openclaw.md](https://unpkg.com/openclaw@2026.11.13/docs/start/why-openclaw.md)
- Heartbeat retired: `agents.defaults.heartbeat` removed as of 2026-11-29 (doctor migration `doctor-top-level-heartbeat`). — [CHANGELOG 2026.11.13](https://unpkg.com/openclaw@2026.11.13/CHANGELOG.md). Runtime no longer reads `HEARTBEAT.md`. "Scratch is not a scheduler." Quiet result = `NO_REPLY` or `record_result` `no_change`. Event follow-ups (a background process finishing, a blocked task) use ordinary session execution and need no recurring monitor. — [docs/gateway/heartbeat.md](https://unpkg.com/openclaw@2026.11.13/docs/gateway/heartbeat.md)

### Inferences
- The arc is "a fun personal hack with full access" → "a hardened multi-user platform". Most Dec 2026 complexity (roles, grants, provenance lineage, PostgreSQL state) serves teams. The personal-assistant path still runs with sandbox and approvals off.
- The Jan 2026 memory proposal (Markdown canon, FTS-first, typed facts with sources) is close to a "plain files + literal search" design. The project later added embeddings by default (OpenAI). It never dropped Markdown as the canon.

### Gaps
- No primary post titled "lessons learned" or "what I'd do differently" from Steinberger or the foundation was found. The talk page is an AI summary, and the video itself was not watched.
- The exact release where nested sub-agents, exec approvals and dreaming arrived was not pinned (the full GitHub CHANGELOG was not read; the package CHANGELOG covers only the last release).

## 2. Voice: Voice Wake, Talk mode, push-to-talk

### Takeaway
There are three voice paths. **Voice Wake**: one Gateway-owned global wake-word list, matched by each device's on-device recognizer. On macOS it refuses to run without on-device recognition and never falls back to the network. The heard command is forwarded as an ordinary chat message into the active session. **Push-to-talk** is explicit (hold Right Option on macOS; `talk.ptt.*` commands on iOS) and may use network speech recognition. **Talk mode**: a listen → send transcript → wait for the full reply → speak loop, with "interrupt on speech" on by default. An optional realtime speech-to-speech path (OpenAI realtime / GPT-Live, Google) lets the voice model consult the OpenClaw agent through a tool under Gateway policy. Recognition can be local; TTS defaults to cloud (ElevenLabs), with local options (MLX, system voice). [corrected: the Dec 2026 `talk` reference lists no default for `talk.provider` ("-"); ElevenLabs is only the example config's choice. It was the sole TTS in the Jan 2026 docs.]

### Cited Findings
**Voice Wake (Gateway-owned list)**
- Wake words are "one global list owned by the Gateway"; there are no per-node lists. Stored in the state DB `~/.openclaw/state/openclaw.sqlite`, keys `voicewake.triggers` and `voicewake.routing`. Legacy `settings/voicewake.json` is read only by `doctor --fix`. — [docs/nodes/voicewake.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/voicewake.md)
- `voicewake.set` keeps at most 32 triggers of ≤ 64 UTF-16 units. An empty list falls back to the defaults **`openclaw`, `claude`, `computer`** (Jan 2026 defaults: `clawd`, `claude`, `computer`, per [clawdbot docs/voicewake.md](https://unpkg.com/clawdbot@2026.1.4/docs/voicewake.md)). — same
- Routing: trigger → target, where a target is `{mode:"current"}`, `{agentId}` or `{sessionKey}`; ≤ 32 routes. Route matching lowercases and strips punctuation. Events `voicewake.changed` / `voicewake.routing.changed` go to every client and node, plus a snapshot on connect. — same
- Android: on-device recognition. It can keep listening in the background while the node foreground service holds the mic. It pauses while Talk, dictation, voice-note capture or message speech owns audio. — same

**macOS Voice Wake and PTT** ([docs/platforms/mac/voicewake.md](https://unpkg.com/openclaw@2026.11.13/docs/platforms/mac/voicewake.md))
- Needs macOS 26.2+. "Voice Wake requires Apple Speech to support on-device recognition for the selected language. The app refuses to start passive wake-word listening when that local-only contract is unavailable; it never falls back to network recognition." PTT, Talk and Quick Chat dictation "are explicit user actions and may use Apple Speech network services".
- The wake engine is an always-on Apple Speech recognizer matching trigger tokens (`swabbleTriggerWords`), not a dedicated keyword-spotting model. It fires only after a pause between the wake word and the next word (`triggerPauseWindow` = 0.55 s). Silence ends capture: `silenceWindow` 2.0 s, or 5.0 s if only the trigger was heard. Hard stop `captureHardStop` = 120 s. Debounce 350 ms after a send.
- Push-to-talk: hold Right Option. On release it waits up to 1.5 s for final results, then forwards; an empty capture is dismissed. PTT pauses the wake runtime to avoid competing audio taps. Entering Talk mode cancels PTT without forwarding.
- How a voice turn enters a session: `VoiceWakeForwarder` picks the active WebChat session key, else the main session. It derives the delivery channel from that session's delivery context (default WebChat). It prepends a machine-hint line (host name) to the transcript. On failure the overlay keeps the transcript for manual retry. "Sent" means the Gateway accepted it, not that the run finished.
- Settings: trigger/send chimes; whether wake starts Talk Mode; "Shift-to-stop"; mic test panel (uses the wake pipeline without forwarding).

**iOS** ([docs/platforms/ios.md](https://unpkg.com/openclaw@2026.11.13/docs/platforms/ios.md))
- Voice Wake "sends recognized commands to the active session; use Talk mode for spoken assistant replies". Switching chats or Gateways cancels pending Voice Wake commands and discards buffered recognition.
- Talk-capable iOS nodes may declare `talk.ptt.start`, `talk.ptt.stop`, `talk.ptt.cancel`, `talk.ptt.once`; the Gateway allows them by default for trusted Talk-capable nodes.
- Chat composer: tap the mic for dictation, use its menu to record a voice note, or use the inline Talk control for realtime voice.

**Talk mode** ([docs/nodes/talk.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/talk.md); [docs/nodes/talk/macos-relay.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/talk/macos-relay.md))
- Native Talk loop: native speech recognition (Apple Speech "may use network services") → Gateway chat in the active session → `talk.speak` TTS. macOS waits for Gateway run completion and then speaks that run's complete reply; "a slow local model does not expire a separate app-side response window". Replies are also written to WebChat.
- Interruption: `interruptOnSpeech` default `true`. If the user talks during playback, "playback stops and the interruption timestamp is noted for the next prompt". Unchanged since Jan 2026 ([clawdbot docs/talk.md](https://unpkg.com/clawdbot@2026.1.4/docs/talk.md)).
- `silenceTimeoutMs` default 700 ms (macOS/Android) or 900 ms (iOS). Replies dominated by fenced code are spoken as a short "look at the screen" message.
- Voice directive: the reply may start with one JSON line `{ "voice": "<id>", "once": true }` (also `speed`, `stability`, `lang`, …). It is stripped before TTS.
- TTS providers: `elevenlabs` (default model `eleven_multilingual_v2`), `mlx` (local, default `mlx-community/Soprano-80M-bf16`, Fish S2 Pro voice cloning from a reference clip), `system`. Android falls back to system TTS only if the `talk.speak` RPC is unavailable.
- Realtime: `talk.realtime` with `mode`, `transport` (`webrtc` / `provider-websocket` / `gateway-relay`), `brain` (`agent-consult` routes realtime tool calls through Gateway policy; `direct-tools` legacy; `none` = transcription only). On macOS the relay activates only if config selects `realtime` + `gateway-relay` + `agent-consult` **and** the Mac opts in locally (default off). Bounds: 8 concurrent sessions per Gateway, 30-min TTL, 60-s single-use browser offer tokens. "GPT-Live handles interruption natively."
- Echo/interruption on iPhone relay: on the built-in speaker, mic and playback share one audio engine with voice processing (echo cancellation keeps the mic open and allows local speech interruption). Headset sessions use separate engines. Without voice processing, mic input is suppressed during playback.
- Talk session ownership: voice transcripts and agent replies stay in the same session. Explicit Stop cancels the active run and its pending approval; a device revocation does not cancel an already admitted consultation. — [docs/nodes/talk/session-ownership.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/talk/session-ownership.md)
- Transcription-only clients: `talk.session.create({mode:"transcription", brain:"none"})` for captions or dictation without an assistant voice. — [docs/nodes/talk.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/talk.md)

**Inbound voice notes (STT)** ([docs/nodes/audio.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/audio.md))
- Auto-detect order: (1) the active reply model, if it takes audio; (2) any configured provider auth (priority Groq, OpenAI, xAI, Deepgram, Google, SenseAudio, ElevenLabs, Mistral), "so a configured API key always wins over a local binary"; (3) only then local CLIs (`whisper-cli`, `sherpa-onnx-offline`, `parakeet-mlx` on Apple Silicon, Python `whisper`). The transcript replaces the message body as an `[Audio]` block.
- Origin anecdote: an extensionless audio file arrived. The agent "used ffmpeg to convert it" and transcribed it with OpenAI's API. — [Lex Fridman transcript](https://lexfridman.com/peter-steinberger-transcript/)

### Inferences
- OpenClaw's only "local-only" guarantee is in passive wake detection. Everything after the trigger, and any explicit action, may go to the cloud. Inbound-audio STT prefers a cloud key over a local model when both exist. A privacy-first design would need the opposite default.
- The wake design (a full ASR stream matching tokens, a pause gate after the name, 2 s / 5 s silence windows, a 120 s hard stop, chime on trigger) is a close, documented analogue of "name inside continuous recording". The 0.55 s pause-after-trigger rule is a cheap guard against false triggers when the name appears mid-sentence.
- Interruption is handled by stopping playback and passing an interruption timestamp to the next prompt. The model is told it was cut off; nothing is retried automatically.

### Gaps
- No docs on wake false-trigger rates, battery cost, or the exact recognizer on iOS (assumed Apple Speech). Whether wake is "local-only" on iOS the way it is on macOS is not stated.
- The Voice overlay page (`/platforms/mac/voice-overlay`) and the Talk client-UI page were not read.

## 3. Exec approvals and elevated mode

### Takeaway
Exec approvals are a host-side guardrail (Gateway host or node/macOS app) layered on top of tool policy. Modes: `deny`, `allowlist`, `ask`, `auto`, `full`. **Default for gateway/node hosts is `security: full`, `ask: off`, i.e. no prompts** (a sandbox host defaults to `deny`). When a prompt is needed, it shows on connected approval clients: Control UI, macOS/iOS/Android apps, API clients with the approvals capability, and, for interactive runs, chat channels via `/approve` or reactions. If no surface answers, `askFallback` (default `deny`) applies. Elevated mode is only a sandbox escape hatch with its own sender allowlists.

### Cited Findings
([docs/tools/exec-approvals.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/exec-approvals.md) unless noted)
- "Commands run only when policy + allowlist + (optional) user approval all agree." Effective policy is the **stricter** of `tools.exec.*` and the approvals defaults; approvals "can only tighten". Enforced locally on the execution host: the Gateway process, or the node runner (macOS companion app or headless node host).
- Modes (`tools.exec.mode`): `deny` (block host exec), `allowlist` (only allowlisted, no asking), `ask` (allowlist, ask on misses), `auto` (allowlist matches run; an eligible miss is reviewed with allow-once / deny-with-reason / escalate to a human), `full` (no ordinary prompts). Legacy pair `security` (`deny|allowlist|full`) + `ask` (`off|on-miss|always`); doctor migrates e.g. `security: full, ask: off` → `mode: full`.
- **Defaults:** `security` = `full` for gateway/node hosts and `deny` for a sandbox host; `ask` = `off`; `askFallback` = `deny` (used when a prompt is needed but no UI is available or it times out). `strictInlineEval` default `false`; when true it requires approval for `python -c`, `node -e` and similar even in full mode.
- Trust model: "Approvals reduce accidental execution risk, but are not a per-user auth boundary or filesystem read-only policy." An approved node-host run binds cwd, exact argv, env and the pinned executable path. For scripts it binds one concrete file operand; if the file changes before execution, the run is denied.
- Allowlist entries are glob patterns; "Always allow" entries are bound to exact argv + cwd. `autoAllowSkills` treats executables referenced by known skills as allowlisted on nodes. The docs advise keeping it `false` for strict trust.
- Where the user approves: native chat approval clients get affordances (Matrix reactions ✅ allow once, ♾️ allow always, ❌ deny, with `/approve …` fallback). The macOS app shows native approval panels, kept out of screen snapshots, and refuses computer-use input while approvals are pending. For a node exec approved in chat, the decision is awaited inside the same tool call; closing the turn invalidates it, and a late approval cannot restart it.
- Cron/automation approvals [corrected: this covers gateway-host automation runs; node-host automation execs stay fully headless, with no cards, until node execution gets its own standing-grant path] go **only** to connected approval clients (Control UI, macOS/iOS/Android apps, API clients); "chat channels never receive automation approvals". With no surface connected, the request is denied at once. "Always allow" on an automation mints a **standing grant** bound to agent + job definition + exact command/cwd/env. It breaks on any byte change or job edit, lives until revoked by default (`tools.exec.grantExpiryDays` unset), and is listed and revocable via Settings → Approvals or `openclaw approvals grants list|revoke`.
- Policy is stored in `~/.openclaw/state/openclaw.sqlite#exec_approvals_config`. The UI snapshot "cannot authorize execution"; saves need the last observed hash. Inspect with `openclaw approvals get`, `openclaw exec-policy show`.
- Elevated ([docs/tools/elevated.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/elevated.md)): only matters when the agent is sandboxed. `/elevated on|ask` = run on host and keep approvals; `/elevated full` = run on host and skip approvals if host policy is already full/off; `/elevated off`. Precedence: inline directive > session override > `agents.defaults.elevatedDefault`. Gates: `tools.elevated.enabled`, `tools.elevated.allowFrom.<channel>`, plus per-agent gates that can only restrict. No bundled channel supplies a fallback allowlist. Elevated cannot override a tool-policy deny or a role-required sandbox.

### Inferences
- The default posture is "trust the operator, no prompts". Approvals exist mainly for sandboxed or team setups. For a design whose assistant has no exec tools at all, none of this machinery is needed. The transferable ideas are narrow: bind an approval to the exact operation, default to deny when nobody can answer, and never deliver approval prompts for background jobs into chat.

### Gaps
- The `/approve` chat-forwarding details (Slack/Discord/Telegram) and approval timeouts sit on `exec-approvals-advanced.md`, which was not read.

## 4. Memory details: flush, dreaming, provenance, memory_search

### Takeaway
By Dec 2026, memory is a tiered pipeline:
- `AGENTS.md`: human-written only.
- Curated core (`MEMORY.md`, `USER.md`): written only by the "dreaming" consolidation pass or an explicit user request.
- Episodic tier (daily notes, transcripts): retrieved by search, never injected at session start.
- `DREAMS.md`: for human review only.

Every indexed chunk carries a closed origin class (`owner`/`agent`/`untrusted`/`system`) and a session kind. Cron, heartbeat and sub-agent output, and anything untrusted or system-derived, can never be promoted. Content recalled from memory is marked so it is never re-learned. Search is hybrid BM25 + embeddings with fixed recency/importance/MMR rules; provider `none` gives FTS-only.

### Cited Findings
**Pre-compaction memory flush**
- Jan 2026 design: `memoryFlush.enabled: true`, `softThresholdTokens: 4000`. Trigger when the token estimate crosses `contextWindow − reserveTokensFloor(20000) − softThresholdTokens`. systemPrompt "Session nearing compaction. Store durable memories now."; prompt "Write any lasting notes to memory/YYYY-MM-DD.md; reply with NO_REPLY if nothing to store." One flush per compaction cycle. Skipped if the workspace is read-only. — [openclaw@2026.1.29 docs/concepts/memory.md](https://unpkg.com/openclaw@2026.1.29/docs/concepts/memory.md)
- Dec 2026: the example config shows `memoryFlush: { enabled: true, softThresholdTokens: 6000, forceFlushTranscriptBytes: "2mb" }`. `forceFlushTranscriptBytes` forces a flush when the model-visible transcript reaches that size, even if token counters are stale. The flush uses the session model and its fallback chain ("to keep memory extraction local, use a local model"). It waits until reply delivery has settled. Flush turns disable provider server-side compaction "so memory extraction sees the unsummarized history". `notifyUser` (default false) announces a degraded flush. — [config-agents/heartbeat-compaction-and-streaming.md](https://unpkg.com/openclaw@2026.11.13/docs/gateway/config-agents/heartbeat-compaction-and-streaming.md); [concepts/compaction.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/compaction.md)
- A flush "records the least-trusted class for the whole file"; trusted lines in a downgraded file lose promotion eligibility. — [concepts/memory-architecture.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md)

**Design principles (vendor, Dec 2026)** — [memory-architecture.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md)
- "No hidden state" (every memory surface is an editable file). "Writing is the hard part": retrieval over notes files "is competitive with far heavier designs"; "what was written matters more than how it is indexed" (cites LongMemEval). "The write path is the security boundary": "Content-level scanning of memory cannot catch poisoned facts reliably", so provenance is enforced at write time. "Fixed checks, model judgment inside them." "Failures never block replies."
- Production audits found "the overwhelming majority of auto-captured memories" were "restatements of runtime instructions, heartbeat noise, and recall feedback loops". Hence session-kind gating and recall-loop prevention ("A fact recalled one hundred times stays one fact").
- Tier table: Instructions (`AGENTS.md`, human only, always injected); Curated core (`MEMORY.md`, `USER.md`, dreaming or direct user request, injected at start when provenance is eligible); Episodic (daily notes and transcripts, agent/flush/capture, on recall only); Prospective (standing intents in SQLite, cron); Review (`DREAMS.md`, never injected).
- Provenance columns "the model cannot write through prose". Origin class is closed: `owner` (typed by owner in a trusted channel), `agent` (derived by the agent from owner content), `untrusted` (web pages, tool output, non-owner group participants), `system` (heartbeat prompts, cron preambles). Undeterminable origin is never defaulted to `owner`. Also stored: session kind, observed timestamp, supersession key.
- Turn taint: a tool result declaring network-sourced content (web fetch, browser, search) taints every later assistant message in that turn as `untrusted`, until the next user message. Gap admitted: tools that don't declare this (e.g. local file reads) don't taint.
- Session indexing coalesces transcript changes over a 5-s window.

**Dreaming** — [concepts/dreaming.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/dreaming.md)
- On by default. One managed cron job, `dreaming.frequency` default `0 3 * * *` (03:00 daily). Phases light → REM → deep. Only deep writes `MEMORY.md`.
- Deep phase: weighted ranking, with gates `minScore`, `minRecallCount`, `minUniqueQueries` that must all pass. Weights: relevance 0.30, frequency 0.24, query diversity 0.15, recency 0.15, consolidation (multi-day recurrence) 0.10, conceptual richness 0.06. Snippets are re-read from live daily files (stale or deleted ones skipped). Candidates with `untrusted`/`system` provenance are removed before the prompt is built ("structural taint gate, not a score penalty"). The model returns **operation decisions** (add/merge/supersede), not prose. [corrected: the page says only "operation decisions"; add/merge/supersede are the counts logged to `DREAMS.md`, not a listed operation set.] The writer applies them. A rewrite is accepted only if it keeps prior entries within `phases.deep.maxPriorEntryLossFraction`, keeps every candidate's `Source: path#Lx-Ly`, fits the bootstrap budget, and parses. Otherwise it falls back to append-only. The previous `MEMORY.md` is saved in SQLite first.
- Promoted entries carry `<!-- trigger: … -->` (≤ 3 concept tags) and `<!-- importance: 1–10 -->`.
- Transcript ingestion: only interactive sessions; cron, heartbeat, sub-agent and unknown sessions are excluded. "Transcript text is not secret-masked before ingestion."
- `DREAMS.md` "Dream Diary": one short narrative entry per useful sweep, plus added/merged/superseded counts and diff-style highlights. It is "for human reading … not a promotion source". Review and recovery: `openclaw memory rem-harness --grounded` (preview), `rem-backfill` (reversible), `--rollback`; `session-backfill --agent <id>` (preview, `--apply`, `--rollback`). Dreaming completions run on the sub-agent queue at background priority.
- Cites sleep-time compute (arXiv:2504.13171) and Generative Agents (arXiv:2304.03442).

**Provenance controls** — [concepts/memory-provenance.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-provenance.md)
- Three records: chunk provenance (trust gating), entry origins (entry → source session, in SQLite), curated-write records (which files to review in a purge).
- `openclaw memory forget --agent <id> --session <id> [--dry-run]` deletes tracked artifacts and records the session as forgotten. There is no confirmation prompt without `--dry-run`. It does not delete original transcripts or "every freeform memory edit".
- Admission policy `memoryPolicy.excludeSessions` (e.g. `hookExternalContentSources: ["gmail"]`) keeps sources out of dreaming and backfill, but not out of direct writes.
- Handwritten notes and direct agent edits may lack origins.

**memory_search** — [concepts/memory-search.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-search.md); [reference/memory-config.md](https://unpkg.com/openclaw@2026.11.13/docs/reference/memory-config.md)
- Defaults: `memory.search.query.maxResults` = **6** (wiki/combined corpora 10), `minScore` = **0.35** (on relevance before decay). Fixed rules: hybrid relevance × recency decay (dated daily notes, **30-day half-life**; `MEMORY.md`/`USER.md` evergreen) × importance, then MMR with fixed λ **0.7**. No query-time model call. Tool arg `maxResults` (aliases `max_results`, `limit`).
- Keyword-only mode: `memory.search.provider: "none"` → status `fts-only`. Keyword search requires every term first. Only if nothing matches does it retry once with any term plus language-specific expansion. SQLite BM25; separate filename/path index. Default embeddings are OpenAI. If the endpoint answers 404/405/501 it is recorded and search falls back to keyword-only with no further embedding calls; 401/403/429/5xx → keyword-only until the next check.
- Auto-injection: strong trigger matches on promoted, trusted entries may inject up to **3** compact memories per eligible interactive turn. Daily notes and transcripts are never auto-injected.

### Inferences
- OpenClaw's own conclusions match a "reviewable document written by one gated pass, with sources" design. Its stated lessons: put curation in a background pass, not the reply path; enforce trust at write time by provenance, not by scanning content; let the model choose operations while code applies them with source references and loss limits; keep a human-readable diff journal. The main difference is that its curated file is promoted by recall statistics, not by human review.
- The "overwhelming majority" of auto-captured memories being heartbeat noise and restated instructions is a strong argument for never letting check-ins or system prompts feed long-term memory.

### Gaps
- Default numeric values of the dreaming gates (`minScore`/`minRecallCount`/`minUniqueQueries` for promotion) and of `maxPriorEntryLossFraction` were not found in the pages read. [corrected: `dreaming.md` gives `phases.deep.maxPriorEntryLossFraction` default `0.25`; the three gate defaults are still unconfirmed.] The 0.35 is the search `minScore`, not necessarily the dreaming gate.
- Whether `softThresholdTokens` 6000 is the Dec 2026 default or only an example value is unclear.

## 5. Sub-agents: sessions_spawn, depth, context, result return

### Takeaway
Sub-agents went from "cannot spawn sub-agents" (Jan 2026) to recursive delegation, default depth **5**. Results return one level at a time through "completion delivery" (push, not polling). Children start with an **isolated** transcript by default, with the task in a user message; `context: "fork"` copies the parent transcript. Children always lose messaging/cron/gateway tools [corrected: only *hidden* sub-agents always lose them; visible spawns (`visible: true`) are interactive sessions under ordinary policy. Isolated is the default for non-thread spawns; thread-bound spawns default to fork] and must return a real result: `NO_REPLY` does not count.

### Cited Findings
- Limits (`agents.defaults.subagents.*`): `maxSpawnDepth` default 5 (range 1–5); `maxChildrenPerAgent` default 5 (1–20) active children per session; `maxConcurrent` default 8 running children per spawning session; `runTimeoutSeconds` default 0 (no timeout); `announceTimeoutMs` e.g. 120000. Separately, `tools.swarm.maxConcurrent` defaults to 32. Session keys: depth 0 `agent:<id>:main`, depth 1 `agent:<id>:subagent:<uuid>`. Orchestrators below the cap get `sessions_spawn`, `subagents`, `sessions_list`, `sessions_history`; leaves get none. — [tools/subagents/nesting.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/nesting.md); [operations.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/operations.md)
- Announce chain: a child announces to its direct parent; the parent synthesizes and announces upward; main delivers to the user. Guidance: "start child work once and wait for completion events instead of building poll loops". — [nesting.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/nesting.md)
- Result return: the child's result is handed to the requester ("delivery does not ask the child to generate a separate announcement"). An exact child `NO_REPLY` or no output "cannot satisfy a missing child result" and triggers missing-answer recovery. The parent's completion turn *may* end with `NO_REPLY`. Results are committed to the requester transcript before the model call, never dispatched twice, and survive restart. 30-minute idle delivery deadline. `expectsCompletionMessage: false` skips delivery. — [tools/subagents/announce.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/announce.md)
- Context: `isolated` (default for non-thread spawns; "keeps token use lower") vs `fork` (branches the requester transcript; thread-bound spawns default to fork). "Use fork sparingly … not a replacement for writing a clear task prompt." The task arrives as a user message after any forked history. The model, and an explicitly selected thinking level, are inherited unless `agents.defaults.subagents.model/thinking` is set; the account is not inherited. — [tools/subagents/tool-reference.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/tool-reference.md)
- System prompt: sub-agents use prompt mode `minimal` and get only `AGENTS.md` (already in the earlier file). Dreaming excludes sub-agent sessions from memory candidates (§4).
- Tool loss: hidden sub-agents always lose `gateway`, `agents_list`, `session_status`, `progress_card`, `cron`, `message`, `sessions_send` and `conversations_*`. — [tools/subagents/tool-policy.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/tool-policy.md)
- Per-sender restriction: senders limited by a channel, group or per-sender tool policy may spawn only hidden helpers of the same agent (no `visible: true`, no other `agentId`, no other cwd). Children inherit the restricted tools and the sender-policy snapshot. — [tool-reference.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/tool-reference.md); [nesting.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents/nesting.md)
- Cost advice: each sub-agent has its own context and token use; set a cheaper sub-agent model. — [tools/subagents.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/subagents.md)

### Inferences
- Patterns worth copying even without sub-agents: isolated context by default with a self-contained brief; a "silent token is not a result" rule for delegated work (while silence stays legal for the parent or a check-in); push completion instead of polling.

### Gaps
- No usage or cost data on how often depth > 1 is used in practice.

## 6. Multi-agent routing, per-agent workspaces, per-sender tool policy

### Takeaway
One Gateway can host many isolated agents. Each agent has its own workspace, `agentDir` (auth profiles, model registry) and SQLite session store. Inbound messages are routed by **bindings** on (channel, accountId, peer, guild/team), most-specific match first. A second agent can be a separate job, not only a separate persona. Per-sender tool policy (`tools.toolsBySender`, in the earlier file) also limits what that sender's turns may spawn.

### Cited Findings
- Each agent: its own workspace (`AGENTS.md`/`SOUL.md`/`USER.md`), `agentDir` (`~/.openclaw/agents/<id>/agent`, auth + model registry), session store `<agentDir>/openclaw-agent.sqlite`. "Never reuse agentDir across agents." Default single-agent: `agentId` `main`, session key `agent:main:main`. Other agents' workspaces: `<stateDir>/workspace-<agentId>`. A workspace is the default cwd, "not a hard sandbox". — [concepts/multi-agent.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/multi-agent.md)
- Bindings: "the most-specific match wins". Tier order: exact peer, parent peer, peer wildcard, guild+roles, guild, team, account, channel, fallback owner. Multiple match fields are ANDed. Peer bindings always win over channel-wide rules. Example: route different WhatsApp DMs on one number to different agents by sender E.164; replies still come from the same number. — same
- Skills per agent: `agents.defaults.skills` baseline; `agents.entries.*.skills` **replaces** it, does not merge. Plugin storage (e.g. wiki) is not split per agent automatically. — same
- `openclaw agents add <id> [--role --workspace --model --bind <channel[:accountId]>]`. Agent provenance is recorded (`operator` vs `agent`-created). — same
- A multi-agent fleet needs an explicit `agents.defaults.systemAgent.agentId` to own background jobs such as dreaming. — [concepts/dreaming.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/dreaming.md)
- Voice: Talk sessions need an unambiguous owner (`talk.agentId` or an agent-prefixed `sessionKey`). Wake-word routes can target an `agentId` or a `sessionKey`. — [talk/session-ownership.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/talk/session-ownership.md); [nodes/voicewake.md](https://unpkg.com/openclaw@2026.11.13/docs/nodes/voicewake.md)

### Inferences
- The "job agent" idea (its own instructions, skills and schedule, sharing one Gateway) is the OpenClaw counterpart of a separately configured secretary process. Routing a wake word to a specific agent or session is the voice counterpart.

### Gaps
- `concepts/agent-bindings` and `channels/channel-routing` were not read in full.

## 7. Post-mortems and power-user lessons

### Takeaway
No formal maintainer post-mortem exists. The closest sources:
- The Lex Fridman interview: built with full access and no sandbox; don't use small or local models because of prompt injection; prefer CLIs to MCP; heartbeat is "just a cron job".
- The AI Engineer Europe talk: advisory flood; core overload pushed features into plugins; owner-only personal agents; untrusted web/email; per-channel tone; feature discipline.
- The project's own docs now say plainly that defaults are single-operator and unsandboxed.

Power-user write-ups found were mostly teasers or secondary. They point to memory-file bloat driving API cost and to dedicated accounts for safety.

### Cited Findings
- Steinberger on scale of security reports and triage: a severity score does not establish exploitability; exposure, permissions and default configuration matter. — [ai.engineer](https://www.ai.engineer/talks/zgNvts_2TUE-state-of-the-claw)
- Users exposed the web backend to the internet against the docs. He now recommends a private network. "I underestimated those people" (about name-squatters during the rename). — [Lex Fridman transcript](https://lexfridman.com/peter-steinberger-transcript/)
- Rename lessons from official lore: bots sniped the X handle within seconds and his renamed personal GitHub account within minutes; a scam token launched within minutes. — [docs/start/lore.md](https://unpkg.com/openclaw@2026.11.13/docs/start/lore.md)
- Power user (Kory Becker, 10 Mar 2026, a month of 24/7 use): no Mac Mini needed; local LLMs "a trap" for most; memory and credentials go to remote LLMs, so use dedicated accounts; bloated memory files cause large API bills. Teaser page only, details paywalled elsewhere. — [dev.to](https://dev.to/primaryobjects/my-first-month-running-openclaw-nonstop-heres-what-everyone-gets-wrong-1ni2)

### Inferences
- The lessons that apply to a voice-note secretary: (a) the memory write path, not retrieval, decides quality and safety; (b) periodic "anything to say?" model calls are costly and their output pollutes memory unless it is excluded; (c) small or local models are weaker against injection, so do not use them for tool-using agents that read untrusted text; (d) per-channel tone matters: spoken replies need to be shorter than text.

### Gaps
- The full talk video, a Pragmatic Engineer-style interview and the foundation launch blog (`openclaw.ai/blog/introducing-openclaw-foundation/`) were not read. The power-user posts found were thin or secondary.

## Verification (fact-check pass)

Checked 2026-12-09 against the cited pages (unpkg package docs, Lex Fridman transcript). One line per claim.

1. **Origin: one-hour WhatsApp relay, `-p`, full access, no sandbox, "surprise me" heartbeat, "just a cron job in the end".** confirmed. All phrases are in the transcript. "WA Relay" is Lex's wording. "Hadn't built sandboxing in yet" is about putting the bot on Discord. "Surprise me" ran "every, like, half an hour".
2. **Jan 2026 memory proposal: Markdown canon, rebuildable SQLite FTS5 index, typed facts.** confirmed. The quote is exact, and so is "always rebuildable from Markdown". Confidence applies only to opinions (`O(c=…)`). The canon also includes `memory.md` and the curated `bank/` pages, not only the daily files.
3. **"Sandboxing and exec approvals are off by default…", exec `full`/`off`, `askFallback` `deny`.** confirmed. The quote is from `why-openclaw.md` § "What we do not claim". The exec defaults are from `exec-approvals.md`.
4. **Five exec modes; automation approvals only to approval apps, denied with none connected; standing grant until revoked.** corrected (scope). Everything else holds. This applies to gateway-host automation (cron). Node-host automation stays headless. API clients with the approvals capability also receive cards. Grants are bound to agent + job definition + command/cwd/env. They last until revoked unless `grantExpiryDays` is set.
5. **macOS Voice Wake on-device only; PTT/Talk/dictation may use network; 0.55 s / 2.0 s / 5.0 s / 120 s; forwarded into the active session.** confirmed. The page says it word for word. "Active session" = the active WebChat session key, else the main session.
6. **Gateway-owned wake list, defaults `openclaw`/`claude`/`computer`, ≤ 32 × 64; routes to current/agentId/sessionKey.** confirmed. The limit is 64 UTF-16 code units. The defaults apply when the normalized list is empty.
7. **Talk loop, `interruptOnSpeech` true with interruption timestamp, `silenceTimeoutMs` 700/900, default TTS ElevenLabs.** corrected. The loop, interrupt and timeouts are confirmed (`talk.md` and `talk/macos-relay.md`). The Dec 2026 reference gives no default `provider` ("-"); ElevenLabs appears only in the example config. It was the only TTS in Jan 2026.
8. **Memory principles, "overwhelming majority" audit finding, session-kind gating, recall-loop prevention, closed origin classes.** confirmed. The text is exact. The "production audits" are not cited or described further on the page.
9. **Dreaming daily 03:00, gated deep phase, structural untrusted/system drop, operation decisions, Source refs, loss limit, budget, backup, `DREAMS.md`.** corrected (detail). All points hold. The page does not name the operations as add/merge/supersede: those are the counts written to `DREAMS.md`. The prior-entry loss limit defaults to 0.25. The "backup" is a copy of the previous `MEMORY.md` kept in SQLite plugin state.
10. **Pre-compaction flush: 4000, `contextWindow − reserveTokensFloor(20000) − soft`, the NO_REPLY prompt; Dec example 6000 + `2mb`.** confirmed. In Jan 2026 the values appear as the config block; only the prompts are explicitly called "default". The Dec 2026 values are an example config, not stated defaults.
11. **`memory_search` 6 / 0.35, 30-day half-life, evergreen `MEMORY.md`/`USER.md`, MMR λ 0.7, provider `none` = FTS-only BM25, ≤ 3 auto-injected.** confirmed. All values are in `memory-config.md`. The `fts-only` status and BM25 are in `memory-search.md`.
12. **Sub-agents: "cannot spawn" (Jan) → depth 5 / children 5 / concurrent 8; isolated default; always lose message/cron/gateway; push one level at a time; `NO_REPLY` not a result.** corrected. The numbers, push delivery and the `NO_REPLY` rule are confirmed. Tool loss is "always" only for **hidden** sub-agents. Isolated is the default only for non-thread spawns; thread-bound spawns default to fork.
