# Hermes Agent (Nous Research), state as of December 2026

Researched 2026-12-09. Primary sources: the GitHub repo, its releases and security pages, and the official docs. The docs moved: `hermes-agent.nousresearch.com/...` now 301-redirects to `hermesagent.com/...` (observed while fetching). Docs pages carry no per-page version or date, so "current" below means "as served on 2026-12-09". **v1.0.0 "The Olympus Release" was published 2026-12-08, one day before this research.** The docs may describe v1.0 or late v0.23.x behaviour.

## Architecture: process model, gateway/channels, CLI/TUI, providers, terminal backends, sandboxing

### Takeaway
Hermes is a self-hosted Python agent (MIT). Since v0.23, **one gateway process per machine owns all sessions** and runs the messaging channels, cron ticks and maintenance. Front ends are the CLI/TUI, Desktop, an opt-in Webapp and editor adapters (ACP). Shell work goes through six pluggable terminal backends. The vendor's own security policy says the **OS is the only real security boundary**; everything inside the process (approvals, scanners) is "accident prevention".

### Cited Findings
- Repo `NousResearch/hermes-agent`: MIT; ~269.3k stars, 61.5k forks, 5k+ open issues, ~84,945 commits on `main` (fetched 2026-12-09). Folders include `agent`, `gateway`, `tools`, `cron`, `skills`, `plugins`, `tui_gateway`, `ui-tui`. Tagline: "The agent that grows with you." — [GitHub](https://github.com/NousResearch/hermes-agent)
- Releases:
  - Latest stable is `v1.0.0` "The Olympus Release", 2026-12-08. Its theme is an always-running agent: redesigned Desktop/Webapp, Hermes Cloud machines after sign-in, background start at login, a "self-managing prompt cache", and crash-resumable subagents (`delegation.auto_resume: true`). It was published with some CI tests waived, which the notes blame on harness problems.
  - Before it: `v0.23.6`, 2026-12-01/02, ~586 merged PRs. It moved Feishu/Lark, QQ Bot, DingTalk and Weixin into plugins and **removed the ByteRover and RetainDB memory providers**. [corrected: the release notes say they "are removed", but the current memory docs still mention "the unsupported Hermes Labs ByteRover and RetainDB plugins" in the plugin catalog. They were removed from core, and unsupported catalog plugins remain.]
  - Canary builds are tagged `canary.<UTC timestamp>-v<version>`.
  - [GitHub releases](https://github.com/NousResearch/hermes-agent/releases)
- Release history per an independent community report (Hermes Atlas, not affiliated with Nous):
  - v0.22.0 "Threshold" (Oct 13, 2026) and v0.23.0 "Hearth" (Nov 5, 2026).
  - Upstream moved from calendar tags (e.g. v2026.4.16) to SemVer. [corrected/dated: per Atlas, v0.21.5 was tagged `v2026.9.24` and its successor v0.21.6 (Oct 8, 2026) was the first SemVer tag. The GitHub releases page itself does not describe the switch.]
  - v0.22 requires Python 3.14 and added local llama.cpp model installs, signed desktop packages and a 600-entry plugin catalog.
  - v0.23 made "one gateway own all sessions per machine", added an opt-in Webapp, and added Group Chat routing with a four-hop cap on bot-to-bot exchanges. The catalog grew past 1,050 entries.
  - The number of built-in skills fell from 58 to 44.
  - [Hermes Atlas Nov 2026](https://hermesatlas.com/reports/state-of-hermes-november-2026)
- Channels: Telegram, Discord, Slack, WhatsApp, Signal, Email, Home Assistant and CLI, "all from a single gateway process". Voice memos on messaging platforms are transcribed. — [GitHub](https://github.com/NousResearch/hermes-agent). The vendor comparison also lists Matrix and Mattermost in migration, and SimpleX appears in a CVE (below) — [Vendor compare](https://hermesagent.com/compare/openclaw.md)
- CLI/TUI: multiline editing, slash-command autocomplete, history, interrupt-and-redirect, streaming tool output; `hermes model`, `hermes tools`, `hermes gateway`. — [GitHub](https://github.com/NousResearch/hermes-agent)
- Providers: Nous Portal ("300+ models"), OpenRouter, OpenAI, custom OpenAI-compatible endpoints and others. Paid Nous Portal plans bundle model use with hosted search, image and speech tools. Hermes Cloud, a hosted 24/7 Hermes, was announced Nov 9, 2026. — [GitHub](https://github.com/NousResearch/hermes-agent); [Vendor compare](https://hermesagent.com/compare/openclaw.md)
- Terminal backends: `local`, Docker, SSH, Modal, Daytona and Vercel Sandbox, plus Singularity/Apptainer as a plugin. Daytona and Modal hibernate when idle. — [GitHub](https://github.com/NousResearch/hermes-agent)
- Docker hardening:
  - Flags: `--cap-drop ALL`, with `DAC_OVERRIDE`, `CHOWN` and `FOWNER` added back; `no-new-privileges`; `--pids-limit 256`; `/tmp` tmpfs 512m; `/var/tmp` tmpfs `noexec` 256m.
  - Defaults: `container_cpu: 1`, `container_memory: 5120` MB, `container_disk: 51200` MB, `container_persistent: true`.
  - Credential files are mounted read-only.
  - On container backends the dangerous-command check is **skipped**.
  - [Security docs](https://hermesagent.com/docs/user-guide/security)
- Security policy threat model:
  - "The only security boundary against an adversarial LLM is the operating system."
  - Terminal-backend isolation does not cover `execute_code`, MCP subprocesses, plugins, hooks or skill loading.
  - Wrapping the whole process (Docker/Compose or NVIDIA OpenShell) is "the supported posture for untrusted input sources".
  - Plugins and skills run with full agent privileges.
  - Prompt injection alone and bypasses of in-process heuristics are **out of scope**.
  - No bug bounty; 90-day disclosure.
  - [GitHub security](https://github.com/NousResearch/hermes-agent/security)
- Gateway authorization order: per-platform allow-all, DM-pairing list, platform allowlists (`TELEGRAM_ALLOWED_USERS` …), `GATEWAY_ALLOWED_USERS`, `GATEWAY_ALLOW_ALL_USERS`, then deny. `unauthorized_dm_behavior` defaults to `pair`. Pairing codes:
  - 8 characters from a 32-character alphabet, made with `secrets.choice()`.
  - Expire after 1 hour; one request per user per 10 minutes; at most 3 pending codes per platform.
  - 5 failed approvals mean a 1-hour lockout.
  - [Security docs](https://hermesagent.com/docs/user-guide/security)
- OpenClaw import: `hermes plugins install agent-importers` then `hermes import-agent openclaw` (`--dry-run`, `--migrate-secrets`); the old `hermes claw migrate` still works. Claude Code, Codex CLI and Cursor are also covered. — [GitHub](https://github.com/NousResearch/hermes-agent). The vendor page instead names `hermes migrate openclaw`; it archives cron jobs and unmatched plugins for manual review — [Vendor compare](https://hermesagent.com/compare/openclaw.md). The command name differs between these two Nous sources.

### Inferences
- The design is "one always-on daemon + chat channels + a cheap tick loop". The front ends are thin, and all state lives in `~/.hermes/` (files + SQLite). That matches a plain-files, no-vector-DB philosophy.
- Nous explicitly does not treat in-process guards as security. This reinforces doing kill switches (such as a private mode) at the egress or transport layer rather than as prompt rules.

### Gaps
- No internal architecture doc was fetched (the agent loop and the gateway ↔ TUI protocol). The Wake Word and Hermes Desktop pages were not read.
- Full v1.0.0 notes were only partly read (the page was truncated at 100k chars).

## Memory

### Takeaway
Built-in memory is two tiny, capped plain-text files. They are injected as a **frozen snapshot at session start** so the prompt cache survives, and edited with `memory` (`add`/`patch`/`remove`; `replace` removed). Writes are scanned for injection/exfiltration and can optionally require approval. Past conversations are recalled with `session_search` over SQLite FTS5; per current docs it returns raw messages, with no LLM summary. External providers (Honcho etc.) only run beside the built-in files and were moved out of core into plugins.

### Cited Findings
- Files and limits: `~/.hermes/memories/MEMORY.md` holds agent notes, **2,200 chars (~800 tokens)**; `~/.hermes/memories/USER.md` holds the user profile, **1,375 chars (~500 tokens)**. Keys: `memory_char_limit`, `user_char_limit`, `memory_enabled: true`, `user_profile_enabled: true`. — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory)
- No auto-compaction: a write over the cap returns an error, and the agent must consolidate or remove entries first. — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory)
- Frozen snapshot: memory is loaded into the system prompt once at session start and "does not change mid-session", to preserve the prefix cache. Writes reach disk at once but show in the prompt only next session; tool responses show the live state. — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory)
- `memory` tool: `add`, `patch` (replaces a unique span in an entry), `remove` (substring match), with `target: "memory"|"user"`. There is no `read` action. **`replace` was removed** and now errors, pointing to `patch` (no date given). — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory)
- Writes are scanned for prompt injection, credential exfiltration, SSH backdoors and invisible Unicode, and blocked on a match. `write_approval: false` by default. `display.memory_notifications: on`. — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory). The vendor says the approval gate covers both skill and memory writes — [Vendor compare](https://hermesagent.com/compare/openclaw.md)
- Background review ("nudges"): after a turn, an auxiliary agent may save memory or update skills. `auxiliary.background_review.enabled: true`, `defer: auto`, `defer_max_age_s: 1800`. Its input defaults to 75% of the review model's window (cap 600,000, fallback 120,000). Cadence keys are `memory.nudge_interval` and `skills.creation_nudge_interval`; the docs give no defaults, though the Curator page implies roughly every 10 turns for skills. — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory); [Curator docs](https://hermesagent.com/docs/user-guide/features/curator)
- `session_search`: every CLI and messaging session is stored in `~/.hermes/state.db` (SQLite FTS5). Current docs say results are actual messages with "no LLM summarization, no truncation". — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory). **This conflicts with** the README feature list, "FTS5 session search with LLM summarization" — [GitHub](https://github.com/NousResearch/hermes-agent). Probably a behaviour change the README has not caught up with; no date found.
- External providers: Honcho, Hindsight, Supermemory, Mem0, OpenViking, Holographic. They are set up with `hermes memory setup` and run **alongside** built-in memory, never replacing it. The docs give no criteria for when to use one. — [Memory docs](https://hermesagent.com/docs/user-guide/features/memory). Six providers moved out of core into catalog plugins in v0.22 — [Hermes Atlas](https://hermesatlas.com/reports/state-of-hermes-november-2026). ByteRover and RetainDB were removed in v0.23.6 (Dec 2026) — [Releases](https://github.com/NousResearch/hermes-agent/releases). [corrected: the memory docs still list them as "unsupported Hermes Labs" plugins in the catalog, so they were removed from core rather than deleted outright.] The README still advertises "Honcho dialectic user modeling".
- Users and vendor comparisons credit Hermes's memory as the main reason people leave OpenClaw. The evidence is anecdotal (see Reception).

### Inferences
- Nous chose a **tiny curated always-in-prompt core plus on-demand raw search** over a large auto-grown memory. Hard caps force consolidation. A cap breach errors instead of being silently truncated.
- The frozen snapshot is a caching decision: memory edits never break the cached prefix within a session. This mirrors a rule "nothing that changes per request goes into `system`".
- Dropping LLM summaries from `session_search` (if the docs are right) moves toward literal recall with quotes, which suits citation-heavy products.
- Vendor-neutral memory providers are being pushed out to plugins; the built-in file memory is the stable core.

### Gaps
- The default nudge intervals and the exact injection-scan pattern list were not found.
- The date and PR of the `session_search` summarization removal were not found.
- The docs give no guidance on when Honcho is recommended.

## Skills (SKILL.md, progressive disclosure, skill_manage, approval, Curator, hub security)

### Takeaway
Skills are agentskills.io-compatible folders under `~/.hermes/skills/`, loaded in three levels. The agent writes and patches skills with `skill_manage`, **ungated by default**; staged approval is opt-in and does not cover terminal or file-tool edits. The **Curator** checks about weekly when the user is idle. It marks idle agent-made skills stale at 14 days and archives them at 30. LLM consolidation is opt-in. It never deletes. Hub installs pass a scanner with trust tiers.

### Cited Findings
- Location: `~/.hermes/skills/` is the "source of truth" for bundled, hub and agent-made skills. `skills.external_dirs` adds directories; `skills.create_dir` redirects agent-made skills. — [Skills docs](https://hermesagent.com/docs/user-guide/features/skills)
- Frontmatter:
  - Top level: `name`, `description`, `version`, optional `platforms`.
  - Under `metadata.hermes`: `tags`, `category`, `requires_toolsets`, `fallback_for_toolsets`, `requires_tools`, `fallback_for_tools`, `config[]`.
  - Also `required_environment_variables` and `author`.
  - Body sections: When to Use, Procedure, Pitfalls, Verification.
  - [Skills docs](https://hermesagent.com/docs/user-guide/features/skills)
- Progressive disclosure: level 0 `skills_list()` returns name, description and category (~3k tokens); level 1 `skill_view(name)`; level 2 `skill_view(name, path)` for one reference file. — [Skills docs](https://hermesagent.com/docs/user-guide/features/skills)
- `skill_manage` actions:
  - `create`
  - `patch`: `old_string`/`new_string`, preferred; with `content` it replaces the whole file. `edit` is the legacy alias.
  - `delete`
  - `write_file`
  - `remove_file`
  - [Skills docs](https://hermesagent.com/docs/user-guide/features/skills)
- Approval: `skills.write_approval: false` by default. When on, writes are staged in `~/.hermes/pending/skills/` and reviewed with `/skills pending|diff|approve|reject`. The gate does not cover generic file or terminal edits. — [Skills docs](https://hermesagent.com/docs/user-guide/features/skills)
- Hub: sources `official`, `skills-sh`, `well-known`, `url`, `github`, `clawhub`, `lobehub`, `browse-sh`.
  - A built-in scanner checks for exfiltration, prompt injection, destructive commands and supply-chain signals.
  - Trust tiers: `builtin`/`official`, `trusted` (e.g. `openai/skills`, `anthropics/skills`), `community`.
  - `--force` cannot override a `dangerous` verdict.
  - The NVIDIA SkillEvaluator Tier 1 scan is advisory only (`skills.tier1_advisory`).
  - [Skills docs](https://hermesagent.com/docs/user-guide/features/skills)
- Curator trigger: it is not cron. It is checked at CLI start, in gateway housekeeping and on the `hermes serve` timer. A run needs `interval_hours: 168` elapsed and `min_idle_hours: 2` idle. It runs as a background `AIAgent` fork with its own cache. The first pass on a new install waits one full interval. Design issue: #7816. — [Curator docs](https://hermesagent.com/docs/user-guide/features/curator)
- Curator phases:
  - Phase 1, deterministic with no LLM: `stale_after_days: 14` marks a skill stale; `archive_after_days: 30` moves it to `~/.hermes/skills/.archive/`. Skills that are pinned or referenced by any cron job are skipped.
  - Phase 2, `consolidate: false` by default: an LLM patches, merges into umbrella skills, or archives with `absorbed_into`. It costs ~50–100 API calls per sweep.
  - [Curator docs](https://hermesagent.com/docs/user-guide/features/curator)
- Curator safety:
  - It never auto-deletes; purging is explicit (`hermes curator purge`).
  - A tar.gz backup goes to `.curator_backups/` (`keep: 2`). [corrected: the docs say the snapshot (`~/.hermes/skills/.curator_backups/<utc-iso>/skills.tar.gz`) is taken before consolidation passes, **not** before the default prune-only pass. So a default run (consolidation off) makes no tar.gz.]
  - Every mutation is recorded in the ledger `.curator_ledger.jsonl` (5 MB cap).
  - Each run writes `~/.hermes/logs/curator/<ts>/REPORT.md` with an old→new rename map.
  - Usage is tracked in `.usage.json`.
  - [Curator docs](https://hermesagent.com/docs/user-guide/features/curator)
- Curator scope:
  - Curated: only skills created by the background review (`created_by: agent`).
  - Not curated: skills made in the foreground (`/learn`, `skill_manage create`, recorded as `created_by: learn`); hand-written skills (unless handed over with `hermes curator adopt`); hub skills (never); bundled skills (only if `prune_builtins: true`).
  - Pin blocks deletion only. Lock blocks all agent writes, even under `--yolo`.
  - [Curator docs](https://hermesagent.com/docs/user-guide/features/curator)
- Users complain that self-learning can overwrite manual skill edits, and that the agent judges failed tasks as successes, which risks encoding errors into skills. — [Kilo Reddit analysis, Apr–May 2026](https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says) (vendor with a commercial interest in OpenClaw hosting)

### Inferences
- The Curator is Nous's answer to "skill rot". It is mostly deterministic (usage counters plus age), with LLM merging opt-in and every change logged in the ledger with a human-readable report. [corrected: a tar.gz backup is taken only before consolidation passes; archiving is the recoverable step in the default pass.] That pattern carries over to any agent that writes its own procedural memory.
- The pin/lock split and the Curator ignoring human-written skills look like responses to the "overwrites my edits" complaint (inference; no dated link found).

### Gaps
- The date the Curator shipped and the rule for project-local skills were not found.

## Cron / scheduled jobs

### Takeaway
The gateway ticks every 60 s over `~/.hermes/cron/jobs.json`. Every run is a **fresh session**. A reply containing `[SILENT]` is saved but not delivered, while failures always deliver. Pre-run scripts, and script-only `no_agent` jobs with no LLM call, are supported. Cron sessions cannot manage cron, and approvals default to deny.

### Cited Findings
- Tool `cronjob_manage`: `create`, `list`, `update`, `pause`, `resume`, `run`, `remove`, `cancel`. Also `hermes cron …` and `/cron`. — [Cron docs](https://hermesagent.com/docs/user-guide/features/cron)
- Schedule syntax:
  - One-shot: `in 30m`.
  - Interval: `every 2h`.
  - Natural language: `weekdays at 9am`, `daily at 7am` (via `croniter`).
  - Five-field cron; ISO timestamps.
  - Per-job `timezone`.
  - Default repeat: 1 for one-shots, forever otherwise.
  - [Cron docs](https://hermesagent.com/docs/user-guide/features/cron)
- Execution:
  - The gateway ticks every **60 s**; lock file `.tick.lock`.
  - History in `~/.hermes/cron/executions.db`; output in `~/.hermes/cron/output/<job_id>/`.
  - Each run is a fresh session.
  - Model pin per job, else `cron.model`, else the main model.
  - [Cron docs](https://hermesagent.com/docs/user-guide/features/cron)
- `[SILENT]` anywhere in the final reply suppresses delivery, but output is still saved. Failed jobs always deliver. A near-miss marker such as `[SLENT]` that makes up the whole reply also counts as silent. `failure_nudge_threshold: 3`. — [Cron docs](https://hermesagent.com/docs/user-guide/features/cron)
- Scripts:
  - A `script` must live in `$HERMES_HOME/scripts/`; default timeout 3600 s.
  - `no_agent=True` delivers stdout verbatim with no LLM. Empty stdout is a silent tick; a non-zero exit sends an alert.
  - `context_from` chains another job's output; `continuity=true` feeds a job its own last output.
  - Skills attach with `skills=[...]`.
  - [Cron docs](https://hermesagent.com/docs/user-guide/features/cron)
- Delivery: `origin` (default on messaging), `local` (default on CLI), platform names, specific targets (`telegram:<id>`, `discord:#chan`), `all`, comma lists; Desktop `inbox`/`bot-chat`. A "cron Inbox" is mentioned in v0.23.6. — [Cron docs](https://hermesagent.com/docs/user-guide/features/cron); [Releases](https://github.com/NousResearch/hermes-agent/releases)
- Restrictions:
  - Cron tools are disabled inside cron runs (no cron-from-cron).
  - `cron.allow_agent_scheduling: false` by default.
  - Per-job `enabled_toolsets` narrows tools.
  - Approvals in cron: `cron_mode: deny`.
  - Subagents are blocked from `cronjob_manage`.
  - [Cron docs](https://hermesagent.com/docs/user-guide/features/cron); [Security docs](https://hermesagent.com/docs/user-guide/security); [Delegation docs](https://hermesagent.com/docs/user-guide/features/delegation)
- OpenClaw users praise OpenClaw's cron as "deterministic" and trustworthy. Hermes's cron reliability had no comparable user evidence. — [Kilo Reddit analysis](https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says)

### Inferences
- `[SILENT]` plus "failures always deliver" is a clean contract for proactive check-ins that may have nothing to say: the model can opt out, but the operator still sees errors and the transcript is kept.
- Fresh session per run plus `continuity`/`context_from` gives explicit, opt-in state between runs instead of an ever-growing cron conversation.

### Gaps
- No evidence on cron misfire handling after downtime (catch-up vs skip).

## Context: compression, prompt caching, context files, sub-agent delegation

### Takeaway
Compression has two phases. First, old tool outputs are cleared with no LLM. Then the middle is summarised by an auxiliary model, and later compactions update the previous summary instead of rewriting it. The head (system prompt plus first exchange) and a token-budgeted tail are protected. Anthropic caching uses "system_and_3" breakpoints, under strict rules: stable system prompt, no history edits, no model switch. One project context file wins by priority, and all are injection-scanned. Subagents start fresh and return only a summary.

### Cited Findings
- Trigger: `compression.threshold` defaults to 0.50 of the window (floored at 0.75 for windows under 512K), with a gateway safety net at 85%. `threshold_tokens` and `model_thresholds` override. — [Compression & caching](https://hermesagent.com/docs/developer-guide/context-compression-and-caching)
- Protected spans:
  - Head: `protect_first_n` = 3, hardcoded.
  - Tail: `target_ratio` 0.20, `protect_last_n` ≥ 20, `min_tail_user_messages` 1. The `tail_mode: lean` default keeps 2.5% of the window (10K–25K).
  - A tool_call/result pair is never split.
  - [Compression & caching](https://hermesagent.com/docs/developer-guide/context-compression-and-caching)
- Phase 1 replaces old tool outputs over 200 chars with "[Old tool output cleared to save context space]".
- Phase 2 summary via `auxiliary.compression`:
  - Budget: 20% of content, minimum 2,000 tokens, maximum `min(5% ctx, 12,000)`.
  - Iterative: it updates `_previous_summary`.
  - If the summary model's window is smaller than the main model's, the middle is dropped with **no** summary.
  - [Compression & caching](https://hermesagent.com/docs/developer-guide/context-compression-and-caching)
- Caching, strategy "system_and_3": up to 4 `cache_control` breakpoints, on the system prompt and the last 3 non-system messages. `prompt_caching.cache_ttl: "auto"` means 1h for human-paced sessions and 5m for machine-paced ones. The rules:
  - Keep the system prompt stable; compression appends a note only on the first compaction.
  - Never insert or remove history mid-session.
  - Never switch model or credentials mid-session.
  - v1.0.0 advertises a "self-managing prompt cache".
  - [Compression & caching](https://hermesagent.com/docs/developer-guide/context-compression-and-caching); [Releases](https://github.com/NousResearch/hermes-agent/releases)
- Context files:
  - One project file per session, first match wins: `.hermes.md`/`HERMES.md` > `AGENTS.override.md` > `AGENTS.md` > `CLAUDE.md` > `.cursorrules`/`.cursor/rules/*.mdc`.
  - Inside a git repo the AGENTS.md chain from root to cwd is merged.
  - Subdirectories are discovered progressively (once per directory, up to 5 parents up, 32,000-char cap).
  - `SOUL.md` loads only from `~/.hermes/SOUL.md` as the identity (slot #1).
  - Per-file cap 20k–500k chars, scaled to the window; truncation keeps a 70/20 head/tail; read timeout 5 s.
  - The docs are inconsistent on `AGENTS.override.md`.
  - [Context files](https://hermesagent.com/docs/user-guide/features/context-files)
- Context-file scan (overrides, hidden HTML, exfiltration, secret-file reads, invisible characters): a flagged project file is replaced by `[BLOCKED: ...]`. The user's own `SOUL.md` only warns. — [Context files](https://hermesagent.com/docs/user-guide/features/context-files)
- `delegate_task`:
  - Defaults: `max_concurrent_children: 10`, `max_spawn_depth: 1`.
  - A child gets a fresh conversation with only `goal` + `context` and project context files (not SOUL.md). It inherits the parent's toolsets and cannot widen them.
  - The parent sees only the final summary plus `status`; `output_schema` validation is optional.
  - Leaf children are blocked from `delegate_task`, `clarify`, `memory`, `send_message`, `cronjob_manage`.
  - Stall detection at 450 s idle / 1200 s inside a tool.
  - `max_iterations` is unlimited (previously 250, earlier 50).
  - `oneshot_max_children: 2`.
  - [Delegation docs](https://hermesagent.com/docs/user-guide/features/delegation)
- `execute_code` (programmatic tool calling): a Python script calls 7 tools over RPC, and only stdout returns. — [Delegation docs](https://hermesagent.com/docs/user-guide/features/delegation)

### Inferences
- Barring children from `memory`, `send_message`, `clarify` and `cron` means **only the top-level agent talks to the user and writes durable state**. That is a clear single-writer rule.

### Gaps
- The compaction prompt text and the "In Progress/Done" summary template were not fetched verbatim.

## Tools: toolsets, approvals, per-platform tools, MCP

### Takeaway
Tools are grouped in toolsets, enabled per platform with `hermes tools`. Dangerous shell commands go through `approvals.mode: smart`, the default, in which an auxiliary LLM judges risk. A hardline blocklist, protected paths, SSRF blocking and a URL blocklist sit on top. Hermes is a full MCP client (stdio/HTTP/OAuth, include/exclude filters, sampling on). Serving as an MCP server moved from the built-in `hermes mcp serve` to the `mcp-serve` plugin.

### Cited Findings
- Approval modes: `smart` (**default**: an auxiliary LLM auto-denies dangerous commands and escalates uncertain ones), `manual`, `off` (= `--yolo` / `HERMES_YOLO_MODE=1`).
  - `approvals.timeout: 300` s, failing closed.
  - Answers: once / session / always (saved to `command_allowlist`) / deny.
  - Headless `cron_mode`, `single_query_mode` and `unattended_mode` default to `deny`.
  - `approvals.deny` globs are checked before YOLO.
  - The hardline blocklist (`rm -rf /`, fork bomb, mkfs on root, `dd` to a disk) applies even under YOLO.
  - [Security docs](https://hermesagent.com/docs/user-guide/security)
- Protected write paths: `~/.ssh/`, `~/.aws/`, `~/.kube/`, `/etc/sudoers`, `~/.netrc`, `/dev/`, `/proc/`, `/sys/`, Hermes `.env`. Optional `HERMES_WRITE_SAFE_ROOT`. SSRF: private and metadata IPs are blocked (`security.allow_private_urls: false`). — [Security docs](https://hermesagent.com/docs/user-guide/security)
- `security.website_blocklist` covers `web_extract`, browser, `vision_analyze`, `video_analyze` and hub downloads, but **not `web_search`**. — [Security docs](https://hermesagent.com/docs/user-guide/security)
- **Removed:** the external "tirith" scanner; `security.tirith_*` is dropped with no replacement. An advisory for compromised Python packages remains (`hermes doctor --ack`). — [Security docs](https://hermesagent.com/docs/user-guide/security)
- MCP client: `mcp_servers` in `~/.hermes/config.yaml`.
  - Transports: stdio (`command`/`args`/`env`) and HTTP (`url`/`headers`, `auth: oauth`); `${VAR}` expansion.
  - Filters: `tools.include`/`exclude` globs (include wins); `prompts: false`/`resources: false`.
  - Tool names become `mcp_<server>_<tool>`.
  - Sampling is on by default: `max_tokens_cap` 4096, `timeout` 30 s, `max_rpm` 10, `max_tool_rounds` 5.
  - [MCP docs](https://hermesagent.com/docs/user-guide/features/mcp)
- MCP hygiene: stdio servers get only `PATH`, `HOME`, `USER`, `LANG`, `LC_ALL`, `TERM`, `SHELL`, `TMPDIR`, `XDG_*` plus their own `env`. Credentials in errors are redacted. The Dec 4 canary simplified the `hermes mcp` CLI, moved to SDK v2 and redacts credential URLs in list output. — [Security docs](https://hermesagent.com/docs/user-guide/security); [Releases](https://github.com/NousResearch/hermes-agent/releases)
- MCP server (**renamed/moved**): `hermes mcp serve` "used to be built in"; it is now the official plugin `mcp-serve` (`hermes plugins install mcp-serve`, client args `["mcp-serve"]`). It exposes tools to list and read conversations, wait for new messages and send messages across platforms, plus optional web, browser, vision, image, skills and TTS tools. — [MCP docs](https://hermesagent.com/docs/user-guide/features/mcp)

### Inferences
- The default approval decision is made by an LLM ("smart"), and the policy itself says shell denylists are structurally incomplete. Treat Hermes's approvals as UX, not containment.
- Hermes's MCP server exposes **messaging** (read/send conversations), not a knowledge base. Its MCP role is "agent as a hub" rather than "read-only library for other agents".

### Gaps
- No exhaustive toolset list (names like `web`, `browser`, `terminal`, `file`, `vision`, `tts`) was fetched from a primary page.

## Voice

### Takeaway
Voice is real but conventional: push-to-talk or continuous CLI voice chat with silence end-pointing and **barge-in on by default**, a "hey hermes" wake phrase, local faster-whisper STT by default, Edge TTS by default, voice replies in Telegram and Discord, and live Discord voice channels.

### Cited Findings
- CLI: `Ctrl+B` push-to-talk.
  - End-pointing: `silence_duration: 3.0` s, RMS `silence_threshold: 200`, speech confirmed for ≥ 0.3 s.
  - Timeouts: 15 s with no speech; `max_recording_seconds: 120`.
  - The continuous loop stops after 3 empty recordings.
  - The exact word "stop" ends voice chat.
  - [Voice docs](https://hermesagent.com/docs/user-guide/features/voice-mode)
- Barge-in is on by default (multiplier 3.0, grace 0.5 s). Speaking cuts playback, and the agent is told its reply was interrupted. — [Voice docs](https://hermesagent.com/docs/user-guide/features/voice-mode)
- Wake phrase "hey hermes" (configurable) opens a fresh voice session in the CLI, TUI or Desktop. The mechanism is on a separate page I did not read. — [Voice docs](https://hermesagent.com/docs/user-guide/features/voice-mode)
- STT: default `local` faster-whisper `base` (~150 MB). Also `groq` (`whisper-large-v3-turbo`), `openai` (`whisper-1`, `gpt-4o-transcribe`), `mistral`, `xai`, `elevenlabs`, `deepinfra`. Fallback order local > groq > openai. `stt.language: "en"`. — [Voice docs](https://hermesagent.com/docs/user-guide/features/voice-mode)
- TTS: default `edge` (`en-US-AriaNeural`). Also `elevenlabs`, `openai` (`gpt-4o-mini-tts`), local `neutts`, `piper`, `kittentts`, `gemini`, `minimax`, `mistral`, `xai`. Streaming is sentence by sentence. — [Voice docs](https://hermesagent.com/docs/user-guide/features/voice-mode)
- Messaging: `/voice on|tts|off` (off by default). Discord voice channels end an utterance after 1.5 s of silence following ≥ 0.5 s of speech, and listening pauses during TTS to avoid echo. Only allowlisted users and roles are processed. — [Voice docs](https://hermesagent.com/docs/user-guide/features/voice-mode)

### Inferences
- Hermes's voice is a turn-taking chat UX (the agent always answers, and barge-in interrupts the agent). It has no "always-recording, answer only when addressed, never interrupt the user" pattern.

### Gaps
- Wake-word engine details (on-device or not, what is buffered) were not read.

## Reception, criticism, security issues, comparison with OpenClaw

### Takeaway
Hermes is among the most-starred agent repos (~263k stars on Nov 12, ~269k on Dec 9, 2026) and, by anecdotal Reddit analysis, a main destination for users leaving OpenClaw, mostly over memory reliability and easier setup. Critics cite self-evaluation errors (calling failed tasks successful), learning that overwrites manual edits, release instability, fewer integrations, token cost and suspected astroturfing. Several 2026 CVEs and three GitHub advisories (two High, Nov–Dec 2026) exist. The vendor frames the in-process guards as non-boundaries.

### Cited Findings
- Stars: 262,917 on Nov 12, 2026 (+6.5% since Sept 18). The Atlas ecosystem tracks 318 projects. — [Hermes Atlas Nov 2026](https://hermesatlas.com/reports/state-of-hermes-november-2026) (independent community). ~269.3k on Dec 9 — [GitHub](https://github.com/NousResearch/hermes-agent)
- Stability issues per Atlas: v0.22.1 was built from the wrong commit; an oversized plugin catalog made installs silently use stale data until v0.23.1; some sessions could not be deleted. Concentration risk: connectors and onboarding run through Nous services. Opinionated removals (e.g. browser tools) cost users. — [Hermes Atlas](https://hermesatlas.com/reports/state-of-hermes-november-2026)
- Reddit analysis (Kilo, Apr 10 / May 8, 2026; 25 r/openclaw threads, 1,300+ comments; Kilo sells OpenClaw hosting) [note: the article itself does not disclose this; Kilo's own KiloClaw pages advertise "Managed OpenClaw hosting"]:
  - Estimated split: ~35% OpenClaw, ~30% Hermes, ~20% both, ~15% distrust Hermes.
  - Hermes praised for easier setup and defaults, self-generated skills, `/rollback` checkpoints, and memory.
  - Hermes criticised for self-evaluation (failed tasks judged successful), self-learning overwriting manual skill edits, unproven stability, fewer integrations, and suspected coordinated promotion.
  - Spend reports range from ~$1–3/day on budget models to $131/day on Claude Opus.
  - Dual-use pattern: OpenClaw for orchestration and scheduling, Hermes for execution via ACP.
  - [Kilo](https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says)
- Vendor comparison (Nous, sources checked 2026-11-11):
  - Memory: Hermes uses two curated files plus a session DB; OpenClaw uses Markdown memory with "dreaming".
  - Learned skills: OpenClaw applies changes immediately with undo and archives unused skills after 30 days; Hermes offers an optional approval gate.
  - Group chat: Hermes Group Chats of 2–6 bots, each with its own role, model and memory, with a router.
  - Bot Screen: Linux desktop takeover, announced Sep 23, 2026.
  - Hermes Cloud: announced Nov 9, 2026.
  - Telemetry: none by default; metrics are opt-in.
  - [Vendor compare](https://hermesagent.com/compare/openclaw.md)
- Other secondary comparisons frame it this way: OpenClaw is "an always-available assistant integrated into communication tools" with multi-agent control; Hermes offers "single-agent depth" and complex technical automation. — search summaries of [IONOS](https://www.ionos.com/en-ie/digitalguide/server/know-how/hermes-agent-vs-openclaw/) and [Composio](https://composio.dev/blog/openclaw-vs-hermes-agent); not fetched in full
- GitHub security advisories (all reported by "unsupportedpastels"):
  - GHSA-8hwc-9vw4-p6q9, **High**, Dec 2, 2026: any allowed chat user could run host shell commands through `/goal gate add`.
  - GHSA-p22p-9ph6-gmrh, **High**, Nov 19, 2026: Bot Desktop screen env file sets arbitrary environment variables.
  - GHSA-rfch-f32v-386j, Moderate, Dec 7, 2026: plugin enable-gate bypass, an incomplete fix of GHSA-mcfc-hp25-cjv7.
  - [GitHub security](https://github.com/NousResearch/hermes-agent/security)
- CVEs (2026; details only from search-result summaries of Rapid7, GitLab and PT Security, not verified against NVD):
  - CVE-2026-7397: symlink following in `tools/file_tools.py`, fixed in 0.9.0.
  - CVE-2026-9353: skills-guard injection, CVSS 7.3, fixed in 0.15.0 ([GitLab advisory](https://advisories.gitlab.com/pypi/hermes-agent/CVE-2026-9353/)).
  - CVE-2026-9368: sandbox issue in the code-execution tool, up to 2026.4.16.
  - CVE-2026-9352: info disclosure in the gateway, CVSS 5.3; vendor reportedly did not respond.
  - CVE-2026-10548: credential-file sync.
  - CVE-2026-17432: SimpleX gateway access control, 2026.6.5.
  - CVE-2026-9354: Slack/Mattermost output escaping.
  - [Rapid7 CVE-2026-7397](https://www.rapid7.com/db/vulnerabilities/cve-2026-7397/)
- Kilo noted "no agent-specific CVEs as of April 2026". That is contradicted by the later CVE entries above (several affect versions from spring 2026). — [Kilo](https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says)

### Inferences
- The repeated High advisories are on the **gateway and chat-command surface** (an allowed chat user could reach the host shell) and on desktop/env plumbing. Exposing an agent to messaging channels is the main attack surface, more than memory or skills.
- The "self-evaluation" complaint is the important design caution. An agent that grades its own success and then writes skills or memory from that grade compounds errors. Gated writes, human review and literal sources are the counter.

### Gaps
- No independent benchmark of memory quality (Hermes vs OpenClaw) was found; all evidence is anecdotal or from vendors.
- The CVE details were not verified on NVD, and fixed versions for the 2026 GHSAs were not read.
- No first-hand Hacker News or Reddit threads were read directly (only via the Kilo analysis).

## Verification (fact-check pass)

Checked 2026-12-09 against the cited sources (re-fetched), plus one independent source where needed.

1. **Memory files and caps; no auto-compaction:** confirmed. The docs give MEMORY.md 2,200 chars (~800 tokens) and USER.md 1,375 chars (~500 tokens), and say "Memory does not auto-compact". The tool returns an error over the cap.
2. **Frozen snapshot; add/patch/remove; `replace` removed:** confirmed. The docs say the injection "never changes mid-session", writes appear next session, there is "no `replace` action", and calling it errors and points to `patch`.
3. **Write scanning; approval off by default:** confirmed. Writes matching prompt injection, credential exfiltration or SSH backdoors, or containing invisible Unicode, are blocked. `write_approval` and `skills.write_approval` both default to `false`.
4. **session_search / README conflict; external providers; ByteRover and RetainDB:** corrected. The FTS5 `state.db` and the "no LLM summarization, no truncation" wording are confirmed, and the README still says "FTS5 session search with LLM summarization". Providers run "alongside" built-in memory. The v0.23.6 release notes say ByteRover and RetainDB "are removed", but the memory docs still list them as "unsupported Hermes Labs" catalog plugins. The source for the removal is the releases page, not the memory docs.
5. **Curator:** corrected. Not cron, 168 h interval, 2 h idle, stale at 14 days, archive at 30, consolidation off, never deletes, ledger plus REPORT.md, human/hub/bundled skills untouched: all confirmed. Wrong: "each run takes a tar.gz backup". The snapshot is taken only before consolidation passes, not before the default prune-only pass.
6. **Cron:** confirmed. The 60 s tick, fresh session, `[SILENT]` saved but not delivered, failures always delivered, scripts and `no_agent` jobs, and no cron-from-cron are on the cron page. `cron_mode: deny` is on the security page, not the cron page.
7. **Compression and caching:** confirmed. Default 0.50; phase 1 prunes tool output with no LLM; re-compression updates the previous summary; `system_and_3`; no system-prompt mutation, history edits, or model/credential switches mid-session.
8. **Subagents:** confirmed. Defaults are 10 concurrent and depth 1; a child starts with a fresh conversation and only its final summary returns. Leaves are barred from clarify, memory, send_message and cronjob_manage, and from delegate_task by default (kept at depth ≥ 2).
9. **`smart` default; OS is the only boundary:** confirmed. `smart` ("Use an auxiliary LLM to assess risk") is the default per the security docs, not the GitHub security page. The policy quote is exact, and it calls heuristics "useful… not boundaries" and "accident-prevention".
10. **Two High advisories; `/goal gate add`:** confirmed. GHSA-8hwc-9vw4-p6q9 is High, published Dec 2, 2026; GHSA-p22p-9ph6-gmrh is High, Nov 19, 2026 (fixed in 0.23.2, CVE-2026-130164). "Gateway is the main attack surface" is the notes' inference, not a source statement.
11. **v1.0.0 Olympus on 2026-12-08; theme; SemVer switch:** confirmed. Date and theme (always-running agent, Desktop/Webapp, Hermes Cloud, self-managing prompt cache, resumable subagents) match the releases page, and it follows v0.23.6. The releases page does not describe the SemVer switch. Per Hermes Atlas it happened with v0.21.6 on Oct 8, 2026.
12. **Kilo Reddit analysis:** confirmed. Praise (setup, self-made skills, memory) and criticism (self-evaluation, overwriting manual edits, unproven stability, suspected coordinated promotion) match, as do the ~20% running both, OpenClaw for orchestration and Hermes for execution via ACP. Kilo's KiloClaw is managed OpenClaw hosting, but the article does not disclose this.
