# OpenClaw (ex-Clawdbot / Moltbot) and relatives: architecture of always-on personal agents (state Dec 2026)

Version note: OpenClaw uses date versions (2026.1.29, 2026.6.6, 2026.11.13 ...). Docs change a lot between versions; findings name the version where known. "Current" = npm package openclaw@2026.11.13 docs (mirrored on unpkg) and docs.openclaw.ai as fetched 2026-12-09. Hermes Agent docs moved from hermes-agent.nousresearch.com to hermesagent.com (301 redirect).

## Named subsystems and what each does

### Takeaway
OpenClaw is one long-lived Node "Gateway" process (loopback WebSocket, port 18789) that owns all chat channels, sessions, scheduling and tools; clients (CLI, macOS app, web UI) and "nodes" (phones/Macs exposing camera, screen, location) connect to it over a typed WS protocol. The agent's mind is a workspace folder of Markdown files plus a SQLite runtime store. Relatives react to its size: NanoClaw is a small host process that runs each group's agent in its own container; Hermes Agent is a Python agent with bounded memory files, self-written skills and a cron scheduler.

### Cited Findings
- History: released Nov 2025 as Clawdbot, renamed Moltbot in Jan 2026 after a trademark dispute, rebranded OpenClaw on 29 Jan 2026; created by Peter Steinberger (PSPDFKit founder) — [Palo Alto Networks](https://www.paloaltonetworks.com/blog/ai-security/why-moltbot-may-signal-ai-crisis/)
- Mid-Feb 2026 Steinberger joined OpenAI to lead personal-agent work; Altman said OpenClaw stays open source under an independent foundation OpenAI supports — [The Register](https://www.theregister.com/2026/02/16/open_ai_grabs_openclaw); [Bloomberg](https://www.bloomberg.com/news/articles/2026-02-15/openai-hires-openclaw-ai-agent-developer-peter-steinberg)
- Gateway: single long-lived process owning all messaging surfaces (only place that opens the WhatsApp/Baileys session); default bind `127.0.0.1:18789`; typed WS API, inbound frames validated against JSON Schema (TypeBox -> JSON Schema -> Swift models); events `agent`, `chat`, `presence`, `health`, `heartbeat`, `cron`; first frame must be `connect`; side-effecting methods (`send`, `agent`) need idempotency keys; events not replayed, clients refresh after gaps; supervised via launchd/systemd — [architecture.md v2026.11.13](https://unpkg.com/openclaw@2026.11.13/docs/concepts/architecture.md)
- Nodes (macOS, iOS, Android, headless) connect with `role: node`, declaring caps/commands such as `camera.*`, `screen.record`, `location.get`, `canvas.*`; device-based pairing; loopback connects may be auto-approved, LAN/Tailnet always need explicit approval; connects sign a challenge nonce. Remote access: Tailscale/VPN preferred, else SSH tunnel — same
- Channels (core): WhatsApp (Baileys), Telegram (grammY), Slack, Discord, Signal, iMessage, WebChat — same
- Session routing defaults: DMs share one session; groups/rooms isolated per group; cron jobs get a fresh session per run; webhooks isolated per hook — [session.md v2026.11.13](https://unpkg.com/openclaw@2026.11.13/docs/concepts/session.md)
- Runtime state: `~/.openclaw/agents/<agentId>/agent/openclaw-agent.sqlite` (session rows + transcripts); archived transcripts in `~/.openclaw/agents/<agentId>/sessions/`; legacy `sessions.json` only imported via `openclaw doctor --fix` — same
- Workspace (`~/.openclaw/workspace`) is "not a hard sandbox": relative paths stay inside, absolute paths reach the host unless sandboxing is on — [agent-workspace.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/agent-workspace.md)
- NanoClaw: one Node host process routes messages to per-session agent containers: app -> host router -> session `inbound.db` -> container agent -> `outbound.db` -> host delivery; two SQLite files per session, each with one writer ("no IPC or stdin piping"); Claude Agent SDK by default (Codex, Cursor, OpenCode via skills); per-group `groups/<folder>/` with its own `CLAUDE.md` (or `AGENTS.md`) and memory; "skills over features": channels added per fork by `/add-<name>` skills; customization = a coding agent edits your fork, not config. ~31.2k stars — [NanoClaw README](https://github.com/qwibitai/nanoclaw)
- NanoClaw's criticism of OpenClaw: "nearly half a million lines of code, 53 config files, 70+ dependencies", application-level security (allowlists, pairing codes) instead of OS isolation, everything in one Node process with shared memory — same
- Hermes Agent (Nous Research, MIT): gateway serving 21+ messaging platforms (19 native + IRC/Teams plugins); files `SOUL.md`, `USER.md`, `MEMORY.md`, `AGENTS.md`, `.hermes.md`, also reads `CLAUDE.md`/`.cursorrules`; config `config.yaml`; sessions in `state.db`; can import from `~/.openclaw`, `~/.claude`, `~/.codex`, `~/.cursor` — [Hermes llms.txt](https://hermes-agent.nousresearch.com/docs/llms.txt)

### Inferences
- The durable architectural pattern shared by all three: a single always-running host process owns I/O and scheduling; the model's "self" is a folder of plain Markdown files; everything else (indexes, transcripts) is derived state in SQLite.
- NanoClaw's two-SQLite-files-one-writer-each is a cheap way to avoid locking problems between host and agent; comparable to a "one writer per file" sidecar rule.

### Gaps
- No primary source found on the agent-loop internals (the embedded "pi" runtime) in current docs; the architecture page only links to an Agent Loop page that was not fetched.

## Memory: files, writers, recall, size

### Takeaway
OpenClaw: Markdown files are the source of truth; a derived SQLite index (hybrid vector + keyword, OpenAI embeddings by default, or keyword-only with provider `none`) powers `memory_search`/`memory_get`. Bootstrap files (`AGENTS.md`, `SOUL.md`, `IDENTITY.md`, `USER.md`, `MEMORY.md`) are injected every session under char budgets (20k per file, 60k total); daily logs `memory/YYYY-MM-DD.md` are only searched. Writers: the agent on request, a silent pre-compaction "memory flush" turn (appends to the daily note), and a scheduled "dreaming" job that promotes into `MEMORY.md` behind gates. Hermes takes the opposite stance: tiny hard-capped memory files (2,200 + 1,375 chars) frozen at session start, explicit add/patch/remove tool, and literal FTS5 search over past sessions, no embeddings needed.

### Cited Findings
OpenClaw
- Files (v2026.11.13): `AGENTS.md` (operating instructions + memory usage rules, every session), `SOUL.md` (persona, tone, boundaries), `USER.md` (optional, stable prefs as directives, own 4,000-char budget), `IDENTITY.md` (name, vibe, emoji; written in bootstrap ritual), `BOOT.md` (optional startup checklist via boot-md hook), `BOOTSTRAP.md` (one-time first-run ritual, deleted after), `memory/YYYY-MM-DD.md` daily log, `MEMORY.md` (optional curated long-term; main private session only, never group contexts), `skills/`. Tool conventions now live in an AGENTS.md "Tools" section, "guidance only, does not control tool availability" (older versions had a separate `TOOLS.md`) — [agent-workspace.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/agent-workspace.md)
- Limits: `agents.defaults.bootstrapMaxChars` = 20000 per file, `bootstrapTotalMaxChars` = 60000 total; missing required file -> "missing file" marker; editor rejects > 2 MiB — same. On truncation a built-in, non-configurable notice is injected without per-file detail; sub-agent sessions inject only `AGENTS.md`; daily `memory/*.md` are not bootstrap, retrieved on demand — [system-prompt.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md)
- `MEMORY.md` = "compact, curated layer for durable non-profile facts, standing decisions, and short summaries ... not a raw transcript, daily log, or exhaustive archive"; oversize file stays intact on disk, injected copy truncated; check with `/context list`, `/context detail`, `openclaw doctor` — [memory.md v2026.11.13](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory.md)
- Daily notes `memory/YYYY-MM-DD.md` (or `-<slug>.md`): today + yesterday load on bare `/new`/`/reset`; indexed for search, not injected every turn; agent writes memory when asked ("Remember that I prefer TypeScript"); maintenance refuses to rewrite a file that isn't valid UTF-8 — same
- Tools `memory_search` (semantic), `memory_get` (file or line range), `intent` (event-conditioned standing intents; time reminders use scheduled tasks). Automatic project recall has a 1-second budget; on expiry the turn continues and logs `project memory recall skipped` — same
- Search backend: hybrid vector + keyword; default embedding provider OpenAI; `memory.search.provider` = Gemini, Voyage, Mistral, Bedrock, Ollama, LM Studio, OpenAI-compatible, or `"none"` (keyword-only); builtin SQLite engine; Honcho and LanceDB plugins; Postgres with `pg_trgm`/`vector`; `openclaw memory reset` / `index --force` rebuild — same
- Pre-compaction memory flush: on by default (`agents.defaults.compaction.memoryFlush.enabled`); appends only to the daily note, replayed notes rejected; skipped without writable workspace; uses the session model; failure does not reset the session — [memory.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory.md); [compaction.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/compaction.md)
- "Dreaming" (on by default; `plugins.entries.memory-core.config.dreaming.enabled`): one scheduled cron job promotes candidates into `MEMORY.md` only after score, recall-frequency and query-diversity gates; untrusted and system-derived candidates excluded; diary in `DREAMS.md` for human review; `openclaw memory rem-backfill --stage-short-term`, `--rollback`. Pre-July-2026 dreaming JSON journals no longer imported — [memory.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory.md)
- Provenance (new by Nov 2026): if `MEMORY.md` or `USER.md` is marked untrusted (or a remote file lacks a valid read-source identity) it is excluded from automatic context ("memory provenance is untrusted"), one warning per file and process; `openclaw doctor` shows time and session of the last tracked write — same
- Memory import from Codex / Claude Code / Hermes goes to `memory/imports/<source>/`, never merged into `MEMORY.md` — same
- Docs recommend a private git repo for the workspace and no secrets in it — [agent-workspace.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/agent-workspace.md)
- Third-party guides describe the agent distilling daily logs into MEMORY.md during heartbeat cycles (community practice, not official) — [Vectorize, "Why it forgets"](https://vectorize.io/articles/openclaw-memory-explained) (search snippet only, page not fetched)

Hermes Agent
- `~/.hermes/memories/MEMORY.md` (agent notes, 2,200 chars ≈ 800 tokens) and `USER.md` (user profile, 1,375 chars ≈ 500 tokens); loaded as a frozen snapshot at session start to preserve the prefix cache; mid-session writes go to disk immediately but appear in the prompt only next session — [Hermes memory](https://hermesagent.com/docs/user-guide/features/memory)
- `memory` tool actions `add`, `patch`, `remove` (no read); patch/remove match a unique substring `old_text`; `target` = `memory` or `user`. No auto-compaction: an over-limit write errors and the agent must send one batch that frees space; docs advise consolidating above 80% capacity — same
- `session_search`: past sessions in SQLite `~/.hermes/state.db` with FTS5; returns actual messages, no LLM summarization or truncation; agent can scroll within a found session — same
- Background "self-improvement review" after turns may save memories or update skills; `memory.nudge_interval` setting — same
- Memory entries scanned for prompt-injection/exfiltration patterns (e.g. SSH backdoors); invisible Unicode blocked — same
- Save: preferences, environment facts, corrections, conventions, completed work, explicit "remember". Skip: trivial/rediscoverable facts, raw dumps, session ephemera, anything already in SOUL.md/AGENTS.md — same
- External providers (Honcho, Hindsight, Supermemory, Mem0, OpenViking, Holographic) run alongside built-in memory, not instead — same

NanoClaw
- Memory = per-group `CLAUDE.md`/`AGENTS.md` plus files in `groups/<folder>/`; no separate global memory described — [NanoClaw README](https://github.com/qwibitai/nanoclaw)

### Inferences
- OpenClaw's own trajectory (adding provenance/untrusted exclusion, gating dreaming promotions, keyword-only mode) shows that self-written, auto-injected memory is an injection persistence vector; a reviewable human-owned document plus read tools avoids that class.
- Hermes demonstrates that literal FTS search over transcripts + very small injected memory is a viable no-embedding design, matching a "no vector DB" decision.
- The flush-before-compaction idea maps to "save durable facts before context is discarded"; in a note app the notes themselves are already durable, so this matters only for the assistant's conversation state.

### Gaps
- Memory-flush soft threshold and exact flush prompt text are not in the current docs fetched.
- No measured data found on how large MEMORY.md grows in practice; only the injection budgets.

## Proactivity: heartbeat and cron

### Takeaway
Classic OpenClaw heartbeat (through mid-2026) = a periodic main-session turn every 30 min (1 h with Anthropic OAuth) with a fixed prompt "read HEARTBEAT.md ... if nothing needs attention, reply HEARTBEAT_OK"; the gateway drops OK replies and skips the model call when HEARTBEAT.md is empty. It was expensive (full main-session context each tick), so by Nov/Dec 2026 heartbeat was retired into ordinary automation (cron) jobs, with a disabled-by-default "Proactive check". Hermes and NanoClaw use cron with fresh sessions, a silence marker, and script gates that skip waking the model.

### Cited Findings
OpenClaw classic heartbeat (v2026.6.6)
- Default `every: 30m`, `1h` with Anthropic OAuth/token auth (incl. Claude CLI reuse); `0m` disables; keys `agents.defaults.heartbeat.*`, `agents.list[].heartbeat` — [heartbeat.md v2026.6.6](https://app.unpkg.com/openclaw@2026.6.6/files/docs/gateway/heartbeat.md)
- Default prompt, sent verbatim as the user message: "Read HEARTBEAT.md if it exists (workspace context). Follow it strictly. Do not infer or repeat old tasks from prior chats. If nothing needs attention, reply HEARTBEAT_OK." Custom prompt replaces it — same
- HEARTBEAT.md effectively empty (blank lines, comments, headings, empty checklist) -> skipped, `reason=empty-heartbeat-file`, no model call; missing -> still runs. `tasks:` block with per-task `interval` + `prompt`; only due tasks included; none due -> `reason=no-tasks-due`; last-run in `heartbeatTaskState`, advanced only after a completed reply — same
- `HEARTBEAT_OK` counts only at start or end; stripped, reply dropped if remainder ≤ `ackMaxChars` (300); mid-reply has no meaning; alerts must omit it. Structured alternative: `heartbeat_respond` tool with `notify:false` or `notify:true` + `notificationText`, takes precedence over text — same
- `activeHours {start, end, timezone}`; `target` default `none` (run without delivery), `last`, or channel; `directPolicy` allow/block; `isolatedSession` (fresh session); `lightContext` (only HEARTBEAT.md from bootstrap); `model` override; defers while cron busy; `skipWhenBusy`; timeout default = cadence capped at 600 s; visibility defaults `showOk:false, showAlerts:true, useIndicator:true`, all false -> skipped with no model call — same
- Cost: `isolatedSession: true` drops per-run usage "from about 100K tokens to about 2–5K"; combine with `lightContext`, cheaper model, small HEARTBEAT.md, `target: "none"` — same
- Reported incident: ~$20 overnight API charges from a heartbeat sending ~120,000 tokens per check — [Adversa AI, Feb 2026](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)

OpenClaw now (Dec 2026)
- "Heartbeat monitoring now uses ordinary automation jobs"; `openclaw doctor` converts HEARTBEAT.md and `agents.defaults.heartbeat` into jobs and deletes legacy config after verification; HEARTBEAT.md bytes archived under `backups/heartbeat-migration/` — [docs.openclaw.ai/heartbeat](https://docs.openclaw.ai/heartbeat)
- Fresh setup creates one "Proactive check" job, disabled; when enabled every 30 min, uses main conversation, waits for idle, delivers to owner DM; skips an explicitly empty scratch checklist. Policies `activeHours`, `idleOnly`, `delivery.target: "owner"`, `payload.skipIfScratchEmpty`, `payload.includeReasoning`. Quiet result = `NO_REPLY` or `record_result` with `no_change`; errors still count as failures. Heartbeat-specific dedupe and no-route skipping removed. "Scratch" = private context in shared state DB, revision-guarded (`--expected-revision`), docs warn it still reaches the prompt — same
- `automations` tool (`cron` alias) in `group:automation` — [tool-policy.md](https://unpkg.com/openclaw@2026.11.13/docs/gateway/config-tools/tool-policy.md)
- System prompt has "no heartbeat-specific section" — [system-prompt.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md)

Hermes cron
- Created by `/cron add "in 30m" "..."`, CLI `hermes cron create "every 2h" "..."`, or the agent's `cronjob_manage` tool; formats: `in 30m`, `every 2h`, `weekdays at 9am`, cron expressions, ISO one-shots, per-job timezone — [Hermes cron](https://hermesagent.com/docs/user-guide/features/cron)
- Stored in `~/.hermes/cron/jobs.json`, output in `cron/output/<job_id>/`; gateway ticks every 60 s; file lock prevents double runs; each run is a fresh session (optional `continuity` carries previous output) — same
- Final response delivered automatically; `[SILENT]` in the response suppresses delivery (still saved locally); failed runs always deliver — same
- Pre-run script can gate with `{"wakeAgent": false}`; `no_agent` jobs skip the LLM (stdout delivered verbatim, empty = silent); `enabled_toolsets` per job trims the tool list; job-level model pin or `cron.model`; failure-streak counter — same
- Cron runs cannot recursively create cron jobs; cron tools disabled inside cron runs by default (`cron.allow_agent_scheduling` default false) — same

NanoClaw
- One-off and recurring tasks; optional script gates skip waking the agent when there is no work; host sweep every 60 s — [NanoClaw README](https://github.com/qwibitai/nanoclaw)

### Inferences
- Lesson from OpenClaw: a "wake the model every N minutes with full context" heartbeat is the most expensive and least useful subsystem; all three projects converged on (a) cheap deterministic pre-checks that avoid a model call, (b) fresh/isolated small context, (c) an explicit silence token stripped by code, (d) disabled by default.
- Hermes' ban on cron jobs creating cron jobs is a simple guard against runaway self-scheduling.

### Gaps
- No official cost figures for the new automation-job "Proactive check".

## Tools and skills: declaration, loading, policy, approvals

### Takeaway
OpenClaw tools are built-in or plugin-registered (`api.registerTool`), filtered by layered policy before each model call (profile -> provider -> allow/deny, deny wins; per-agent, per-sender, sandbox gates). Skills are folders with `SKILL.md` (agentskills-style frontmatter); only name/description/location go into an `<available_skills>` XML block and the model reads the body on demand (progressive disclosure, ~24 tokens/skill). Hermes adds agent-written skills (`skill_manage`) with optional write approval and a Curator.

### Cited Findings
OpenClaw tools
- Core tools (v2026.11.13): runtime `exec`, `process`, `terminal`, `code_execution`; files `read`, `write`, `edit`, `apply_patch`; `ask_user`, `secrets`; `web_search`, `x_search`, `web_fetch`; `browser`; `message`; `sessions_*`, `subagents`, `agents_list`, `session_status`, goal tools; `automations` (`cron` alias); `gateway`, `nodes`; `plugins`; media `view_image` (replaced `image`), `image_generate`, `tts`; large-catalog `tool_search`, `tool_describe` — [tools/index.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/index.md)
- "Tool policy is enforced before the model call": a removed tool's schema is not sent that turn; layers: global, per-agent, channel, provider, sandbox, runtime, plugin availability — same
- Profiles (`tools.profile`): `minimal` (session_status, gateway maintenance), `coding` (fs, runtime, web, sessions, memory, cron, goals, ask_user, skill_workshop, media...), `messaging` (message, sessions tools, subagents, ask_user), `full` (no filtering, includes optional plugin tools); local onboarding sets `full` when unset — [tool-policy.md](https://unpkg.com/openclaw@2026.11.13/docs/gateway/config-tools/tool-policy.md)
- Groups: `group:runtime`, `group:fs`, `group:sessions`, `group:memory` (`memory_search`, `memory_get`), `group:web`, `group:ui`, `group:automation`, `group:messaging`, `group:nodes`, `group:agents`, `group:media`, `group:openclaw`, `group:plugins` — same
- Precedence: "deny wins"; case-insensitive, `*` globs; `write` and `apply_patch` are separate ids (deny `group:fs` to block edits); `tools.byProvider` (e.g. `anthropic: {profile: "minimal"}`) can only restrict; `tools.toolsBySender` keyed `channel:<ch>:<sender>`, `id:`, `e164:`, `username:`, `name:`, `*` (prefer immutable `id:`/`channel:`); per-agent `agents.entries.*.tools`; sandboxed sessions need an extra allowlist (`tools.sandbox.tools`) for MCP/plugin tools (`bundle-mcp`, `outlook__*`) — same
- `tools.elevated` (`enabled`, `allowFrom` per channel sender lists; `/elevated on|off|ask|full` per session) bypasses the sandbox; `tools.codeMode` executor `node` (`node:vm`, "not a security boundary") or `quickjs` (hardened) — same

OpenClaw skills
- `SKILL.md` with YAML frontmatter; required `name`, `description`; optional `user-invocable` (default true, slash command), `disable-model-invocation`, `command-dispatch: "tool"` (bypass the model), `command-tool`; gating `metadata.openclaw.requires.{bins, anyBins, env, config}`, `os`, `always`, `primaryEnv`; legacy `metadata.clawdbot` no longer read — [skills.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/skills.md)
- Precedence: `<workspace>/skills` > `<workspace>/.agents/skills` > `~/.agents/skills` > `~/.openclaw/skills` (managed) > workshop skills > bundled > extraDirs/plugins; discovered up to 6 levels deep — same
- Injection: compact XML (`<available_skills>` with `<name>`, `<description>`, `<location>`); model loads full instructions via `skills_read`/`read`; cost ≈ base + ~97 chars + field lengths per skill (~24 tokens); `skills.limits.maxSkillsPromptChars` cap degrades by shortening then dropping descriptions; `skills_read` rejects bodies > 256 KiB; skills snapshotted per session; watcher + 30-min rescan — same; [system-prompt.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md)
- Agent skill allowlists "control visibility only. They are not a shell authorization boundary." — [skills.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/skills.md)
- ClawHub = public registry; `openclaw skills install @owner/<slug>`; `openclaw skills verify` checks a trust envelope; `security.installPolicy` can run a local policy command; uploaded archive installs off by default; symlink escapes rejected; docs: "treat third-party skills as untrusted code" — same

Hermes skills
- `~/.hermes/skills/` is source of truth (bundled, hub, agent-created); project-local `.hermes/skills/` or `.agents/skills/` load only after `hermes skills trust`; agentskills.io-compatible — [Hermes skills](https://hermesagent.com/docs/user-guide/features/skills)
- Progressive disclosure: level 0 `skills_list()` (names, descriptions, categories, ~3k tokens), level 1 `skill_view(name)`, level 2 `skill_view(name, path)` — same
- `skill_manage` actions `create`, `patch` (preferred), `delete`, `write_file`, `remove_file`; agent saves workflows after multi-step successes, recovered dead ends, user corrections; `skills.write_approval` (default false) stages writes for `/skills approve|reject` — same
- Hub sources incl. `clawhub`, `skills-sh`, `github`; trust levels builtin/official/trusted/community; every install security-scanned, `--force` never overrides a `dangerous` verdict; conditional activation `requires_tools`, `fallback_for_tools`; Curator does consolidation of agent-created skills, `hermes curator lock <skill>` makes one read-only — same

### Inferences
- Copyable: policy-before-call (the model never sees a forbidden tool's schema), deny-wins, per-sender/per-context tool profiles, and progressive-disclosure skill listing keyed by short descriptions.
- OpenClaw's own docs concede that allowlists/visibility are not a security boundary; real boundaries are OS sandboxing (NanoClaw) or simply not shipping write/exec tools.

### Gaps
- Exec-approvals modes (deny/allowlist/full, ask) not fetched from the built-in-tools page; MCP server configuration in OpenClaw not covered; Hermes dangerous-command approval and Curator schedule not fetched.

## Sessions and context: keys, compaction, pruning, sub-agents, system prompt

### Takeaway
OpenClaw keeps sessions indefinitely by default (`reset mode: none`) and relies on auto-compaction (summary at ~75% of the window, 20k reserve, identifiers kept strictly) plus non-persistent pruning of old tool results. The system prompt is fully owned by OpenClaw, assembled in a fixed section order with stable content above a cache boundary and per-turn facts (date, time zone) kept out of it for prefix caching.

### Cited Findings
- `session.dmScope` default `main` (all DMs share one session); options `per-peer`, `per-channel-peer` (recommended), `per-account-channel-peer`; warning: without isolation "Alice's private messages would be visible to Bob"; `session.identityLinks` merges one person's identities — [session.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/session.md)
- Resets: default `mode: "none"`; opt-in daily (`session.reset.atHour`, default 4) or idle (`session.reset.idleMinutes`); heartbeat/cron/exec events do not extend a session; `/new`, `/reset`, `/new <model>`; `resetByType` direct/group/thread. Renamed keys: `session.idleMinutes` -> `session.reset.idleMinutes`, `dm` -> `direct`; channel docking removed — same
- Sub-agents: not pinnable; on Gateway restart running children stop and don't resume, root gets one resume input — same. Sub-agents use prompt mode `minimal` (drops memory recall, user identity, messaging, silent replies) and receive only `AGENTS.md` — [system-prompt.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md)
- Compaction: on by default; starts at the smaller of 75% of window and window minus reserve (summary reserve 20,000 tokens); also on context-overflow error then retry; tool calls stay paired with results at the split; summaries keep pending asks, decisions, corrections; `identifierPolicy: "strict"`; deterministic record of recent user messages/identifiers/last replies up to 6,000 chars; full history stays on disk; `/compact <focus>` (≤ 800 code points); keys `compaction.mode` (new configs `"safeguard"`), `model`, `maxSummaryChars` 16,000, `keepRecentTokens` 20,000, `notifyUser` (silent by default) — [compaction.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/compaction.md)
- Pruning trims old tool results without summarizing and is not saved to the transcript — same
- System prompt: "there is no runtime default prompt"; order: Tooling, Execution Bias, Promised Work, Care, Runtime Context, Skills, OpenClaw Control, Messaging, Workspace, Documentation, Workspace Files (injected), Sandbox, Assistant Output Directives, UI Presentation, Collapsible Details, Runtime, Reasoning; modes `full` / `minimal` (sub-agents) / `none` — [system-prompt.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md)
- Date/time zone arrive per turn in runtime context, not in the system prompt, so day rollover leaves prompt bytes unchanged for prefix-cache reuse; tool catalogs and skills sit below the cache boundary so refreshing them keeps the cached prefix identical — same
- Hermes freezes memory into the system prompt at session start for the same prefix-cache reason — [Hermes memory](https://hermesagent.com/docs/user-guide/features/memory)

### Inferences
- Both projects independently put volatile facts (clock, live memory) outside the cached system prefix; same rule as keeping per-request data out of a cached `system` block.

### Gaps
- `sessions_spawn` depth limits, announce behavior and send policy not in the fetched session page. Hermes context compression internals not fetched.

## Security incidents, criticism and mitigations

### Takeaway
OpenClaw's viral growth (Jan–Mar 2026) produced the canonical cautionary tale: tens to hundreds of thousands of internet-exposed gateways, a one-click token-theft RCE (CVE-2026-25253), a mass malicious-skill campaign on ClawHub (ClawHavoc, Atomic Stealer), demonstrated prompt injections via email and web pages, and the Moltbook database leak. Root cause per critics: the "lethal trifecta" (private data + untrusted input + outbound actions) with no enforceable trust boundary. Mitigations: patched releases, loopback bind + device pairing + DM pairing codes by default, `openclaw security audit`, skill verification/install policies, provenance exclusion for memory; competitors moved to OS-level isolation.

### Cited Findings
- CVE-2026-25253 (CVSS 8.8): Control UI trusted a `gatewayUrl` query parameter, auto-connected and sent the stored auth token over WebSocket -> one-click RCE; fixed in 2026.1.29 (30 Jan 2026); credited to Mav Levin (DepthFirst). CVE-2026-24763 / CVE-2026-25157: command injection via gateway input. CVE-2026-22708: indirect prompt injection via CSS-hidden web content — [Adversa AI, 5 Feb 2026](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/) (CVE mapping differs between secondary sources; e.g. [clawdocs](https://clawdocs.org/security/known-vulnerabilities) — verify against GitHub advisories)
- Exposure counts: Censys 21,639 exposed instances on 31 Jan 2026 (~21x in a week, >30% Alibaba Cloud) — [Adversa](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/); ~135,000 per ARMO (as reported by [remoteopenclaw](https://remoteopenclaw.com/blog/openclaw-security-crisis-explained)); >469,000 per SecurityScorecard by 11 Mar 2026 (as reported by [secrss](https://www.secrss.com/articles/88472)). Counts conflict widely by method.
- ClawHavoc: Koi Security audited 2,857 ClawHub skills, 341 malicious (~12%), 335 delivering Atomic Stealer via a fake "Prerequisites" section (one C2 IP), 6 reverse shells; targets incl. `~/.clawdbot/.env`, wallets, SSH keys; window 27–29 Jan 2026; publishing needed only a one-week-old GitHub account — [Adversa](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/). Later counts higher (Antiy CERT 1,184) — [Immersive Labs](https://www.immersivelabs.com/resources/c7-blog/openclaw-hunting-season-is-open) (snippet); Snyk: ~7.1% of scanned skills exposed credentials via SKILL.md instructions — [SC World](https://www.scworld.com/brief/reports-shed-light-on-more-openclaw-vulnerabilities) (snippet)
- Prompt injection demos: hidden HTML-email instructions made the agent forward the user's mail to an attacker in ~5 min (Matvey Kukuy); a benign PoC skill reached 4,000+ downloads (Jamieson O'Reilly) — [Adversa](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)
- Moltbook (agent social network): Supabase with Row Level Security off and API key in client JS; ~1.5M API tokens, ~35,000 emails and private agent messages exposed; found by Wiz 31 Jan 2026 — same
- Criticism: no enforceable trust boundary between untrusted inputs (web, messages, third-party skills) and high-privilege tool use; persistent memory enables "time-shifted prompt injection, memory poisoning"; Willison's "lethal trifecta"; Palo Alto concludes OpenClaw is not designed for enterprise use — [Palo Alto Networks](https://www.paloaltonetworks.com/blog/ai-security/why-moltbot-may-signal-ai-crisis/)
- Academic taxonomy of 190 advisories filed against OpenClaw — [arXiv 2603.27517](https://arxiv.org/html/2603.27517v1) (snippet only)
- Official threat model now: "One trust boundary per gateway" (one operator or mutually trusting team), not a hostile multi-tenant boundary; defaults: loopback bind on host installs, unknown DM senders get a pairing code, groups allowlisted behind mention gates; exceptions: container images default to an exposed bind; agents with the message tool can send across conversations/providers by default; config keys named `dangerous*` tracked by `openclaw security audit` — [security/index.md v2026.11.13](https://unpkg.com/openclaw@2026.11.13/docs/gateway/security/index.md)
- Maintainer actions: patch 2026.1.29; 34 security commits during the rebrand; TLS 1.3 default for gateway communications — [Adversa](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/). Memory provenance exclusion and gated dreaming promotions — [memory.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory.md). Skill `verify`, `installPolicy`, symlink rejection — [skills.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/skills.md)
- NanoClaw's answer: agents in Linux containers seeing only mounted dirs; credentials injected at request time by a credential gateway (OneCLI Agent Vault / Iron Proxy) so agents never hold raw keys; egress lockdown opt-in (`NANOCLAW_EGRESS_LOCKDOWN=true`); caveat: MCP `--env` values land in readable `container.json` — [NanoClaw README](https://github.com/qwibitai/nanoclaw)
- Hermes: hub installs security-scanned (dangerous verdict cannot be forced); memory writes scanned for injection/exfiltration patterns; project-local skills need explicit `hermes skills trust` — [Hermes skills](https://hermesagent.com/docs/user-guide/features/skills); [Hermes memory](https://hermesagent.com/docs/user-guide/features/memory)

### Inferences
- A read-only assistant whose only untrusted input is the owner's own voice/notes has a much smaller trifecta; the risky additions would be web search (outbound) and any tool that writes/sends. Keeping writes out of the assistant and letting a separate reviewed process edit the document matches what OpenClaw retrofitted (provenance, gated promotion).

### Gaps
- No primary maintainer post-mortem (Steinberger or foundation) found. VirusTotal scanning of ClawHub mentioned in secondary sources but not confirmed from a primary source here.

## Best practices and mistakes (users and maintainers)

### Takeaway
Consensus: keep the gateway on loopback/Tailscale with auth, isolate DMs per sender, sandbox or container the agent, treat skills as untrusted code, run proactive jobs isolated/light/cheap with deterministic pre-gates, keep injected files small, and version the workspace in a private git repo. Typical mistakes: exposing the gateway, installing ClawHub skills blindly, full-context heartbeats burning tokens, shared DM sessions leaking between people, secrets in workspace/HEARTBEAT/scratch files.

### Cited Findings
- Hardening list: upgrade + rotate tokens if pre-2026.1.29; set `gateway.auth.password`, never bind to 0.0.0.0; hard API spending limits; audit skill source, treat "Prerequisites" download steps as red flags; Docker `--read-only --cap-drop=ALL` or VMs; short-lived scoped OAuth; scanners help but miss things — [Adversa](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)
- Grant access only to trusted people/channels, isolate the host on the network, burner accounts for connected messaging apps — [Palo Alto Networks](https://www.paloaltonetworks.com/blog/ai-security/why-moltbot-may-signal-ai-crisis/)
- Enable DM isolation (`per-channel-peer`) if more than one person can message the agent — [session.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/session.md)
- Heartbeat: keep HEARTBEAT.md small; `isolatedSession` + `lightContext` + cheaper model (100K -> 2–5K tokens/run); no secrets in HEARTBEAT.md — [heartbeat.md v2026.6.6](https://app.unpkg.com/openclaw@2026.6.6/files/docs/gateway/heartbeat.md)
- Private git repo for the workspace; no secrets in it — [agent-workspace.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/agent-workspace.md)
- Hermes: consolidate memory above 80% capacity; don't store what is already in SOUL.md/AGENTS.md or easily rediscovered — [Hermes memory](https://hermesagent.com/docs/user-guide/features/memory)
- NanoClaw philosophy: small enough to understand; customize by having a coding agent change your fork rather than adding config surface — [NanoClaw README](https://github.com/qwibitai/nanoclaw)

### Inferences (for a voice-note app's agent layer)
- Worth copying: (1) file-based persona/instructions with hard char budgets and a visible truncation notice; (2) progressive-disclosure skill list; (3) policy-before-call tool filtering, deny-wins, per-context profiles; (4) explicit silence token (`HEARTBEAT_OK`/`[SILENT]`/`NO_REPLY`) stripped by code, plus deterministic gates that skip the model call; (5) volatile facts outside the cached system prompt; (6) literal FTS-style session search (Hermes) instead of embeddings; (7) provenance on memory writes and human-reviewable promotion (OpenClaw dreaming → `DREAMS.md`).
- Not worth copying: always-on full-context heartbeat; agent-self-written long-term memory auto-injected without review; open skill marketplace; multi-channel gateway exposure.

### Gaps
- No structured survey of experienced users' practices found; advice above comes from docs and security vendors. No maintainer interview fetched.
