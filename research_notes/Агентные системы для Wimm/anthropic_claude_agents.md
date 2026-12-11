# Anthropic's Claude agents and bots: memory, proactivity, permissions, delivery (as of 9 Dec 2026)

Scope note: the user asked to "check ChatGPT Dots, Hermes, Claude Bot". No Anthropic product is literally called "Claude Bot". The closest Anthropic counterparts are **Claude Duet** (Oct 21, 2026: a proactive personal agent, which the press positions against OpenAI's Dots and Meta's Muse) and **Claude Tag** (a Slack teammate). "Clawdbot" was also the original name of the open-source project now called OpenClaw, which another notes file covers. This file covers Anthropic's own products only.

Source labels: **[vendor]** = Anthropic docs, blog or help center. **[press]** = news or review coverage. **[3rd-party]** = blogs and reverse-engineering. Facts quoted from search-result summaries rather than fetched pages are marked **(snippet)**.

---

## 1. Product map: what each product is, launch date, trigger, memory, permissions

### Takeaway
Anthropic now runs one agent harness, the Claude Code loop, across many surfaces: terminal/IDE, cloud sessions, Cowork (desktop), Chrome, Slack (Tag), a personal proactive app (Duet), and an API (Managed Agents / Agent SDK). Products are started in four ways: by a mention or message, by a schedule (cron), by an event (API `/fire`, GitHub, channel push), or by "ambient" proactivity (Tag, Duet). Memory everywhere is plain files or text documents, not vectors. Permissions use the same parts on every surface: allow/ask/deny rules plus an "auto mode" classifier model. The highest-risk actions always come to a human as explicit approval cards.

### Cited Findings

**Claude Duet** (closest analogue of ChatGPT Dots / a personal "bot")
- Announced Oct 21, 2026 as a research preview with a waitlist, starting with US Pro, Max and Ultra subscribers. It is a standalone iOS/Android app plus claude.ai, "separate from the main Claude app". Anthropic added a safety/privacy follow-up on Oct 23, 2026 — [vendor: Introducing Claude Duet](https://www.claude.com/resources/articles/claude-duet)
- Proactivity: a short morning **daily brief**; it checks connected accounts "every few hours" (the stated reason is to limit usage); it messages the user when something needs attention or a task finishes or needs review; users tell it what they want to hear about and how often. Users write to it by typing or voice in **one ongoing thread**. The page mentions no quiet hours — [vendor](https://www.claude.com/resources/articles/claude-duet)
- Execution: tasks run in a cloud VM with its own browser, so the user's devices can be off. Duet has access to "over 6,000 connectors and plugins". It reuses the user's Claude memory, skills and connected apps — [vendor](https://www.claude.com/resources/articles/claude-duet)
- Approvals: before it sends a message, makes a payment, signs a document or deletes anything, it shows the action and waits. Some actions are forbidden even with approval (trading securities, moving money between accounts). Purchases go through Stripe Link / Shop Pay with spend approval. Other actions are approved by the **auto mode classifier**. Credentials follow the Managed Agents design (the agent never sees passwords or tokens). A dedicated classifier blocks sharing card numbers and government IDs; health and finance information is shared only on explicit instruction — [vendor](https://www.claude.com/resources/articles/claude-duet)
- Built on Claude Opus 5.5 — [press: Digital Trends](https://www.digitaltrends.com/computing/anthropic-unveils-claude-duet-ai-agent/) (snippet)
- Background checks count against the plan's shared usage limits — [vendor](https://www.claude.com/resources/articles/claude-duet)
- Duet "uses and adds to" account memory, and the toggle "Search and reference chats" also controls Duet's access — [vendor: Help Center memory](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context)

**Claude Tag** (Slack; replaced "Claude in Slack")
- Announced Jun 23, 2026; beta for Enterprise and Team; uses Opus 4.8 at launch. It replaces the Claude in Slack app — [vendor: Introducing Claude Tag](https://www.anthropic.com/news/introducing-claude-tag). The forced switch is Aug 3, 2026 (admins could opt in early) — [press: TechRepublic](https://www.techrepublic.com/article/news-anthropic-claude-tag-ai-agent-slack/) (snippet)
- Triggers: an @Claude mention by anyone in a channel. An optional **"ambient"** mode flags relevant information and follows up on threads or tasks that went quiet. It can schedule tasks for itself and work for hours or days. In DMs it uses that user's personal connectors — [vendor](https://www.anthropic.com/news/introducing-claude-tag)
- Memory: it builds context from the channels it is in. Memory is scoped to channels that admins define, and each configuration acts as a separate Claude identity, so a sales Claude does not share memories with an engineering Claude. Cross-channel learning needs permission, and it does not report from private channels — [vendor](https://www.anthropic.com/news/introducing-claude-tag)
- Controls: per-channel tool and data access, an action log showing who requested each task, and token spend limits per organization and per channel. The recommended first step is "test in a private channel". The announcement describes **no per-action approval flow** and does not mention prompt injection — [vendor](https://www.anthropic.com/news/introducing-claude-tag)
- Vendor claim: 65% of the code from Anthropic's product team is created by the internal Claude Tag, which Anthropic calls "the beginning of an evolution of Claude Code" — [vendor](https://www.anthropic.com/news/introducing-claude-tag)

**Claude Cowork** (desktop agent for knowledge work)
- Research preview launched Jan 12, 2026, for Max subscribers on macOS only. It works in folders the user picks — [press: TechCrunch](https://www.techcrunch.com/2026/01/12/anthropics-new-cowork-tool-offers-claude-code-without-the-code/). By about Apr 10, 2026 it was available on all paid plans for macOS and Windows — [press: eWeek](https://www.eweek.com/news/claude-cowork-general-availability-enterprise-controls/) (snippet)
- Shell and code run in a dedicated Linux VM (Apple Virtualization.framework / Hyper-V) with egress filtering. Network egress permissions do **not** cover web fetch, web search or MCP tools, including Claude in Chrome — [vendor: Get started with Cowork](https://support.claude.com/en/articles/13345190-get-started-with-claude-cowork) (snippet)
- Scheduled tasks in Cowork: newer help pages say they run remotely even when the computer sleeps. Older docs say they run only while the device is awake and the app is open. Remote tasks cannot be tied to a local folder — [vendor: Schedule recurring tasks in Cowork](https://support.claude.com/en/articles/13854387-schedule-recurring-tasks-in-claude-cowork) (snippet; the sources conflict)
- Memory: cloud-run Cowork shares memory with Chat; **locally run Cowork sessions don't use memory** — [vendor: Help Center memory](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context)
- User report: scheduled Cowork tasks re-prompt for folder and tool permissions on every run despite "Always allow" — [3rd-party: GitHub issue #47180](https://github.com/anthropics/claude-code/issues/47180) (snippet)

**Claude in Chrome**
- Piloted Aug 2025, later generally available. Attack-rate figures are in section 5 — [vendor: Piloting Claude in Chrome](https://claude.com/blog/claude-for-chrome)

**Claude Code cloud scheduled tasks** (formerly "routines")
- Introduced as "routines" on Apr 14, 2026 — [vendor blog](https://claude.com/resources/articles/introducing-routines-in-claude-code) (snippet). **Renamed** to "cloud scheduled tasks"; the docs say "formerly routines", and `/routines` remains an alias of `/schedule` — [vendor docs: Scheduled tasks](https://code.claude.com/docs/en/routines)
- A task is a saved prompt plus repositories plus connectors, run on Anthropic's cloud or a self-hosted environment. Triggers: a **schedule** (presets or cron; anything more often than hourly is rejected; cron is in UTC unless `CRON_TZ=` is given), **API** (POST `/fire` with a bearer token and optional `text`), or **GitHub** events (with hourly caps). Still a research preview — [vendor docs](https://code.claude.com/docs/en/routines)
- Trust model: when a trigger fires, the saved prompt is the assignment, but the trigger "can't act as approval or consent for actions during the run". `text` sent to `/fire` arrives wrapped in a `<routine-fire-payload>` block marked as untrusted, so the saved prompt must opt in to acting on it. This limits the damage from a leaked token — [vendor docs](https://code.claude.com/docs/en/routines)
- Permissions: runs start in **auto mode** (a classifier) and you choose no permission mode. Ask rules and repeated classifier blocks park the run on a permission prompt that waits for a human. All connectors are included by default, writes included (remove the ones you don't need). Pushes go to `claude/`-prefixed branches. Actions appear as the user's identity. If GitHub is disconnected the task skips runs for up to 72 h and then turns off — [vendor docs](https://code.claude.com/docs/en/routines)
- Memory between runs: each run clones the repositories fresh; there is no built-in run-to-run memory besides the repository and connectors. Auto memory is machine-local and "not shared across machines or cloud environments" — [vendor docs: memory](https://code.claude.com/docs/en/memory)

**Claude Code Channels** (push events into a running session)
- Research preview. Plugins for Telegram, Discord and iMessage (plus a test plugin, "fakechat") poll the platform and push messages into a **running** session. Two-way channels add a reply tool. Pairing works with a code approved in Claude Code, and each channel keeps a **sender allowlist** (other senders are silently dropped). A server must be named in `--channels`; being listed in `.mcp.json` is not enough. CI webhooks and monitoring alerts can also push. Admins can disable channels by policy — [vendor docs: Channels](https://code.claude.com/docs/en/channels) (snippet). Launch reportedly Mar 20, 2026 — [3rd-party: DEV](https://dev.to/alanwest/claude-code-channels-control-your-ai-coding-agent-from-telegram-2b0n) (snippet)

### Inferences
- Duet is Anthropic's answer to "a personal bot that messages you first". Its key design choices: polling "every few hours" (cost-bounded), one daily brief, user-tunable topics and frequency, one ongoing thread, and approvals for every external side effect. The proactivity is **batch and digest**, not real-time interruption.
- Every scheduled or event surface treats the trigger as non-consent and the payload as untrusted data. This could be copied directly for any background or check-in run.

### Gaps
- Duet's exact memory scope, notification controls (quiet hours, rate caps) and what the "every few hours" check reads were not documented on the pages I fetched.
- No official launch date for Claude in Chrome GA was found in this pass.

---

## 2. Claude app memory: how it is written, consolidated, viewed and scoped

### Takeaway
Memory is written **during** the chat as discrete "topics", by the model or on request. A **background** review on paid plans then links, merges and deduplicates topics and moves outdated lines under a **"History" heading, without adding new facts**. Users can see, edit, pause and reset memory. Sensitive categories are excluded by default. Projects get their own memory. Incognito chats and a per-chat toggle exclude a chat from memory.

### Cited Findings (all [vendor: Help Center](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context) unless marked)
- Claude saves memory "as individual topics" as you chat, not as summaries after the chat ends. It saves on its own and on request.
- **Consolidation** (Pro, Max, Ultra): Claude "periodically reviews memory in the background", links related notes, merges duplicates, and moves outdated lines under a "History" heading in the same note. It adds no new facts. Removed lines are kept up to 30 days and can be restored through support within 14 days. Pausing or resetting memory stops the reviews.
- **View/edit**: Settings > Your Claude > "Manage" next to "Your memory". Memories are listed under "Topics" and can be edited or deleted; users can also edit by telling Claude in chat. "Pause memory" keeps memory but stops both using and writing it. "Reset memory" permanently deletes everything, project memories included.
- **Sensitive topics**: off by default (health, race/ethnicity, religion, politics, gender identity and similar). Opt in with "Include sensitive topics in memory". The setting applies only going forward, and each sensitive save shows a notice. Turning it off deletes the sensitive items already saved. **Never saved**: government ID numbers, criminal history, financial account numbers, immigration status.
- **Projects**: each project has its own memory. Inside a project Claude uses that memory plus account memory from non-project chats, never another project's memory. To isolate a project, turn off "Use account memory".
- **Exclusions**: Incognito chats (ghost icon) are kept out of memory and history and are not searched. The per-chat "Memory" toggle in the "+" menu must be set **before the first message**. Chats that used linked Personal Finance accounts are excluded.
- **Chat search** ("Search and reference chats"): paid plans, on by default. Searches **appear as visible tool calls**.
- Defaults: memory is on for Free, Pro, Max and Ultra. For Team/Enterprise, orgs created on or after Oct 31, 2026 start with memory on and older orgs start with it off. HIPAA orgs, government platforms and Claude for Teachers are not on by default. Owners cannot read members' memories, and owner toggles appear in audit logs.
- Deleting a conversation does **not** delete the memories derived from it. Memory is included in data exports. Import from or export to other assistants is "experimental".
- **History of the design (rename/replacement)**: some Team/Enterprise orgs still have a legacy memory **summary regenerated every 24 h**, controlled by the setting "Generate memory from chat history". The current design replaced it with topic files plus consolidation.
- Earlier, in Sep 2025, Claude's memory was analysed as starting with no preloaded profile and retrieving from raw past chats through visible tool calls. Willison called transparency its main upside — [3rd-party: Simon Willison](https://simonwillison.net/2025/Sep/12/claude-memory/) (snippet)

### Inferences
- The consolidation rule "merge, deduplicate, move stale lines to History, **never add facts**" is a cheap, reviewable invariant. It maps well onto a Markdown personal document with a history or "Редакция" section.
- Surfacing memory reads as visible tool calls is Anthropic's main transparency device.

### Gaps
- How often consolidation runs and which model runs it are not stated.
- How "outdated" is decided is not stated.

---

## 3. Claude Code: memory files, auto memory, skills, hooks, permission modes, subagents, background work

### Takeaway
Claude Code keeps two layers of file memory. The human writes **CLAUDE.md** (a hierarchy that loads into every session). Claude writes **auto memory**: a `MEMORY.md` index whose first 200 lines or 25 KB load at start, plus one topic file per memory read on demand. Safety rests on settings (deny rules, sandbox), protected paths and the auto-mode classifier, not on prompt text.

### Cited Findings
- **CLAUDE.md hierarchy**, loaded broad to specific and concatenated, not overriding: managed policy (`/Library/Application Support/ClaudeCode/CLAUDE.md` on macOS), user (`~/.claude/CLAUDE.md`), project (`./CLAUDE.md` or `./.claude/CLAUDE.md`), local (`./CLAUDE.local.md`). Subdirectory CLAUDE.md files load on demand when Claude touches files there. `.claude/rules/*.md` files with a `paths` frontmatter load only for matching files. `@path` imports go up to 4 hops, and imports from outside the project need a one-time approval. Target under 200 lines per file. AGENTS.md is read when no CLAUDE.md exists (v2.1.277+) — [vendor docs: memory](https://code.claude.com/docs/en/memory)
- CLAUDE.md is delivered "as a user message after the system prompt", so compliance is not guaranteed. Hard enforcement belongs in managed settings (`permissions.deny`, `sandbox.enabled`) — [vendor docs](https://code.claude.com/docs/en/memory)
- **Auto memory**: four `type`s (`user`, `feedback`, `project`, `reference`). Claude skips anything derivable from code or git or already in CLAUDE.md, and "doesn't save something every session". Storage: `~/.claude/projects/<project>/memory/MEMORY.md` (index, one line per memory) plus topic files. Only the first **200 lines or 25 KB** of the index load. Near the limit the harness tells Claude to merge or drop stale entries; over the limit it returns an error asking for a rewrite. A `modified` ISO timestamp is stamped into frontmatter on every write [corrected: only when the memory file begins with YAML frontmatter; the docs say "When Claude writes a memory file that begins with YAML frontmatter"]. Memory is machine-local and not synced. It is on by default locally and off by default in self-hosted environments. Switches: `/memory`, `autoMemoryEnabled`, `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`. A background session can turn auto memory off but not on. Subagents do not inherit the main auto memory but may have their own (`memory` field) — [vendor docs](https://code.claude.com/docs/en/memory)
- **Auto Dream / `/dream`** (Claude Code memory consolidation): reported rolling out from late March 2026 behind a feature flag. Reported triggers: at least 24 h since the last consolidation **and** at least 5 sessions — [3rd-party: implicator.ai](https://www.implicator.ai/anthropic-adds-auto-dream-to-claude-code-fixing-memory-decay-between-sessions.md) (snippet; not confirmed in the official memory page I read)
- **Permission modes**: `default` (alias `manual`), `acceptEdits`, `plan`, `auto`, `dontAsk`, `bypassPermissions`. Deny rules block in every mode — [vendor docs: permission modes](https://code.claude.com/docs/en/permission-modes)
- **Auto mode**: a separate classifier model (Claude Sonnet 5 by default) reviews each action not settled by rules. Read-only actions and edits in the working directory are auto-approved. It blocks by default: `curl | bash`, sending sensitive data out, production deploys, mass cloud deletion, granting IAM permissions, force push, `git reset --hard`, merging an unapproved PR, printing live credentials. Boundaries stated in conversation ("don't push") count as block signals. After **3 blocks in a row or 20 in total** it falls back to asking the human. Since v2.1.283 auto is the **default** starting mode for interactive terminal/VS Code sessions, while `claude -p` and the Agent SDK start in `default`. Protected paths (`.git`, `.claude`, `.mcp.json`, shell rc files and others) are never pre-approved by allow rules — [vendor docs](https://code.claude.com/docs/en/permission-modes)
- Subagents are checked at three points: when the task is delegated, at each action, and when their report is reviewed on return — [vendor docs](https://code.claude.com/docs/en/permission-modes)
- **Plan Mode** shows the whole plan up front for edit and approval instead of asking action by action — [vendor: Trustworthy agents, Apr 9, 2026](https://www.anthropic.com/research/trustworthy-agents)
- Background and scheduled work: cloud scheduled tasks, Desktop scheduled tasks (local) and Channels are described in section 1.

### Inferences
- The auto-memory design (a small always-loaded index, topic files on demand, a hard size budget enforced by the harness, a timestamp on each entry, the model told to skip derivable facts) is a direct template for agent memory kept as plain files.

### Gaps
- No official numbers on auto-mode classifier accuracy were found in this pass.
- Hooks were not researched in detail beyond their existence.

---

## 4. Managed Agents, Agent SDK and API context tools: shared tool definitions, sessions, memory, compaction

### Takeaway
One tool definition (an MCP tool) serves every surface. In the SDK it runs as an **in-process MCP server**, with the same naming (`mcp__server__tool`), the same allow/ask/deny rules and the same classifier as Claude Code. Managed Agents add a hosted sandbox, **memory stores mounted as directories** (versioned, auditable, redactable), and "dreaming", which consolidates memory between sessions with an optional human review step.

### Cited Findings
- **Agent SDK custom tools**: defined with `tool()` (TypeScript, Zod schema) or `@tool` (Python) and wrapped by `createSdkMcpServer` / `create_sdk_mcp_server`. The server "runs in-process inside your application, not as a separate process". Tools are named `mcp__{server}__{tool}` and pre-approved through `allowedTools`. TypeScript can set `permission_policy: "always_ask" | "always_deny"` per tool, which routes calls to the `canUseTool` callback. MCP annotations `readOnlyHint` (allows parallel calls), `destructiveHint` (default true), `idempotentHint` and `openWorldHint` are "metadata, not enforcement". In auto or plan mode, set `destructiveHint: true`, or the classifier may approve `always_ask` calls. Tool search is on by default and defers tool schemas — [vendor docs: SDK custom tools](https://code.claude.com/docs/en/agent-sdk/custom-tools)
- To serve the same tools to outside agents, the docs point to a standalone (stdio) MCP server. Python `structuredContent` works only from a standalone server — [vendor docs](https://code.claude.com/docs/en/agent-sdk/custom-tools)
- **Managed Agents memory**: public beta Apr 23, 2026 — [vendor changelog](https://claude.com/changelog/managed-agents-memory-beta). A memory store is "a workspace-scoped collection of text documents". It is mounted at `/mnt/memory/<slug>/` and used with the ordinary file tools, and a description of each mount is auto-added to the system prompt. Limits: 100 kB per memory, 10,000 memories per store, 8 stores per session, `instructions` up to 4,096 characters. The docs advise "many small focused files". `access` defaults to `read_write` and `read_only` is enforced by the filesystem. The docs explicitly warn that an injection can write into memory, which later sessions then read as trusted, so reference material should be read-only. Every change creates an immutable version (`memver_…`) attributed to the session, with audit, rollback and `redact`; versions are kept 30 days. Not eligible for zero data retention — [vendor docs: Using agent memory](https://platform.claude.com/docs/en/managed-agents/memory)
- **Dreaming** (research preview by request, announced May 19, 2026): "a scheduled process … that reviews agent sessions and memory stores". It extracts recurring mistakes, converged workflows and shared preferences, and restructures memory. Developers choose **automatic application or review before apply**. The same post introduced **Outcomes** (a rubric plus a separate grader in its own context; up to +10 points of task success internally) and **multiagent orchestration** (public beta). Vendor-reported: Harvey saw about 6x completion with dreaming — [vendor blog](https://claude.com/blog/new-in-claude-managed-agents)
- Pricing: $0.08 per session-hour on top of tokens — [3rd-party: i-scoop](https://www.i-scoop.eu/claude-managed-agents-memory/) (snippet; not verified on an official pricing page)
- **API context tools**: the memory tool (client-side and file-based; `memory_20250818`), context editing (clears old tool results; beta), and server-side compaction (`compact_20260112` in `context_management.edits`; earlier content blocks are ignored after a compaction block). Anthropic reported +39% over baseline for the memory tool plus context editing, and +29% for context editing alone — [vendor: Context management](https://www.anthropic.com/news/context-management); [vendor docs: Compaction](https://platform.claude.com/docs/en/build-with-claude/compaction.md) (snippet)

### Inferences
- The memory-store warning, with read-only as the default for reference material and versioned writes, is directly relevant to any agent that both reads untrusted notes or web results and writes memory.

### Gaps
- Dreaming's exact cadence and its diff/review UI were not documented in the fetched pages.

---

## 5. Anthropic guidance: proactive agents, long-running harnesses, safety and prompt injection

### Takeaway
Anthropic's published guidance favours: (a) state kept in structured files between sessions (progress log, JSON feature list, git), (b) the agent pausing and asking over assuming, (c) layered injection defences that Anthropic itself says are incomplete, with measured attack success still above zero. Anthropic has **not** published a dedicated "proactive agent" guideline. Its proactivity rules appear only inside products (Duet's brief, polling every few hours and approvals; Tag's opt-in ambient mode).

### Cited Findings
- **"Effective harnesses for long-running agents"** (Nov 26, 2025): an initializer agent writes `init.sh`, `claude-progress.txt`, an initial git commit and a JSON feature list (200+ features, all `passes: false`). Each later session reads git log and the progress file, runs an end-to-end check, works on **one feature at a time**, may only flip `passes`, commits, and leaves a clean state. JSON was chosen because models rewrite Markdown more readily. Browser end-to-end testing (Puppeteer MCP) caught what unit tests missed — [vendor engineering blog](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents)
- **Trustworthy agents** (Apr 9, 2026, Frontier Red Team): five principles (human control, alignment with values, secure interactions, transparency, privacy). Per-tool permissions in Claude.ai/Desktop: always allow, needs approval, or block. Training favours "raising concerns, seeking clarification, or declining to proceed". On complex tasks users interrupt only slightly more often, while Claude's own check-in rate roughly doubles. Injection defences are layered (training, production monitoring, red-teaming), and no layer is a guarantee. Anthropic calls for independent benchmarks for injection resistance — [vendor](https://www.anthropic.com/research/trustworthy-agents)
- The earlier framework post names the core tension of "autonomy versus oversight" — [vendor](https://www.anthropic.com/news/our-framework-for-developing-safe-and-trustworthy-agents) (snippet)
- **Measured attack success rates (browser)**:
  - Chrome pilot, Aug 2025: 123 cases across 29 scenarios. 23.6% without mitigations and 11.2% with them in autonomous mode. On a browser-specific attack set, 35.7% fell to 0% — [vendor](https://claude.com/blog/claude-for-chrome)
  - Nov 2025 (post dated Nov 24, 2025): Opus 4.5 at 8.0% (model alone), 7.6% (old safeguards) and 1.4% (improved safeguards); Sonnet 4.5 at 13.8%, 10.8% and 1.9%. Anthropic adds that no browser agent is immune — [vendor](https://www.anthropic.com/research/prompt-injection-defenses) (snippet of the chart)
- Duet's support materials still tell users to review drafts and approval requests because of prompt injection — [press roundup via search](https://every.to/p/vibe-check-duet-anthropic-s-always-on-agent) (snippet; original wording not verified)

### Inferences
- Even with Anthropic's best safeguards, about 1–2% of targeted injections succeed in browser settings. Read-only tools combined with human approval for any external side effect remain the only robust defence.

### Gaps
- No published attack-success rates were found for Slack (Tag) or Duet specifically.
- No Anthropic guidance was found on when an agent should interrupt a user unprompted.

---

## 6. Reception and criticism

### Takeaway
Duet is reviewed as useful but immature: it is praised for asking before acting and for relevant suggestions, and criticised for background polling that eats shared usage limits, connector gaps in scheduled runs, and no true voice mode. Criticism of the wider ecosystem centres on permission friction and the residual injection risk.

### Cited Findings
- Every's Dan Shipper (early access disclosed; Anthropic had no input): the first personal agent he'd consider "a pro tool". He moved from ChatGPT to about a 50/50 split. Praised: separate channels per recurring topic, a running list of what it is doing and what it needs from him, suggestions he actually wants. Criticised: it can view but not direct his Claude sessions on his computers, weaker email drafts than OpenAI's Dot, scheduled runs can't reach custom connectors, and transcription only instead of a real voice mode. He switched partly because OpenAI's Dot "had become less proactive and had started losing tasks" — [press: Every](https://every.to/p/vibe-check-duet-anthropic-s-always-on-agent)
- Reviews: kompozy 3.9/5 (praises the discipline of asking before acting); eesel 3.5/5 ("shared limits and app gaps bite"). Commentary: polling every few hours spends quota in the background, and proactive alerts can come "at the wrong time about the wrong thing" (suggested fix: turn alerts off and keep the brief) — [kompozy](https://kompozy.io/reviews/claude-duet); [eesel](https://www.eesel.ai/blog/en/claude-duet-review.md) (snippets; SEO/affiliate-style sources, low weight)
- Press framed Duet as Anthropic's "riposte" to Meta's Muse and OpenAI's Dots — [press: CXOToday](https://cxotoday.com/ai/claude-duet-anthropics-riposte-to-meta-muse-openai-dots-and-instinct/) (headline)
- Claude Tag: press called it a "virtual employee"; credits at launch were $25k (Enterprise) and $2.5k (Team) — [press: Fortune](https://fortune.com/2026/06/23/anthropic-claude-tag-virtual-employee-tool-slack/); [TechRepublic](https://www.techrepublic.com/article/news-anthropic-claude-tag-ai-agent-slack/) (snippets)
- Permission friction: scheduled Cowork tasks re-prompt on every run despite "Always allow" — [GitHub issue](https://github.com/anthropics/claude-code/issues/47180) (snippet)

### Inferences
- The reception supports two designs: a digest (morning brief) instead of real-time pings, and a visible "what I'm doing / what I need from you" list.

### Gaps
- No independent quality measurement of the consolidated Claude app memory was found.
- The Verge's hands-on review of Duet was not retrieved.

---

## Verification (fact-check pass)

Checked on 9 Dec 2026 by opening each cited page (plus the routines launch article, the Managed Agents memory changelog and the Chrome pilot post as second sources).

1. **Claude app memory saved as topics; background review on Pro/Max/Ultra links, merges, moves stale lines under "History", adds no facts, keeps removed lines up to 30 days** — confirmed. Help Center states each point; restore through support within 14 days is also stated.
2. **Sensitive topics off by default with a notice per save; IDs, criminal history, account numbers, immigration status never saved; project memory; Incognito and per-chat toggle before first message** — confirmed. All stated on the Help Center page.
3. **Claude Code auto memory: MEMORY.md index (one line per memory) + topic files; first 200 lines or 25 KB load; topic files on demand; harness asks to merge/drop stale entries near the limit; `modified` timestamp on each write** — corrected (minor). All true, except the `modified` field is written only when the memory file begins with YAML frontmatter.
4. **Claude Duet (Oct 21, 2026; waitlist; US Pro/Max/Ultra): morning brief, checks "every few hours" to limit usage, user sets topics and frequency; approval before messages, payments, signing, deleting; securities trading and moving money between accounts off-limits even with approval** — confirmed. Each point matches the vendor article.
5. **Claude Tag (Jun 23, 2026; beta Team/Enterprise) replaced Claude in Slack; @mention, optional ambient mode, self-scheduled tasks; memory scoped to admin-defined channels, separate identity per configuration; per-channel tool access, action log, spend limits; no per-action approval flow** — confirmed. The announcement mentions neither per-action approval nor prompt injection.
6. **Cloud scheduled tasks, introduced as "routines" in April 2026 and renamed; schedule (no more than hourly), API `/fire`, GitHub; start in auto mode; trigger "can't act as approval or consent"; `/fire` text in an untrusted `<routine-fire-payload>` block, saved prompt must opt in** — confirmed. Launch article dated Apr 14, 2026; docs say "formerly routines".
7. **Auto mode: separate classifier (Sonnet 5 by default); default interactive starting mode since v2.1.283; blocks `curl | bash`, sending sensitive data out, force push; falls back to prompting after 3 blocks in a row or 20 in total; deny rules in every mode** — confirmed. The docs add that the thresholds are not configurable and that deny rules also apply in `bypassPermissions`.
8. **Managed Agents memory stores (public beta Apr 23, 2026): text documents mounted under `/mnt/memory/`, ordinary file tools; 100 kB per memory, 10,000 per store, 8 stores per session; immutable, redactable versions; injection warning, `read_only` for reference material** — confirmed. Changelog date and every limit match the docs.
9. **Dreaming (May 19, 2026; research preview on request): scheduled process reviewing sessions and memory stores; automatic or review-first** — confirmed. The blog says it "can update memory automatically, or you can review changes before they land".
10. **Agent SDK: `tool()`/`@tool` in `createSdkMcpServer` runs in-process, named `mcp__server__tool`, same permission rules; TypeScript `always_ask`/`always_deny`; annotations "metadata, not enforcement"** — confirmed. The `permission_policy` field is TypeScript-only and needs Agent SDK v0.3.301+; an unset `destructiveHint` counts as `false` for `always_ask` calls.
11. **Injection success rates: 23.6% → 11.2% (Aug 2025 Chrome pilot); Opus 4.5 1.4% with improved safeguards vs 8.0% model alone (Nov 2025); "no browser agent is immune"** — confirmed, with a sourcing note. The 1.4%/8.0% figures and the immunity sentence are in the Nov 24, 2025 post; the 23.6%/11.2% figures are not on that page and come from the Chrome pilot post (claude.com/blog/claude-for-chrome, Aug 25, 2025), which the body already cites.
12. **Long-running harness guidance (Nov 26, 2025): `claude-progress.txt`, JSON feature list where only `passes` may change, git commits; each session reads them first, runs a check, one feature at a time; JSON because models rewrite Markdown more readily** — confirmed. The article says the model "is less likely to inappropriately change or overwrite JSON files compared to Markdown files"; the session-start check is described as a basic test on the development server.
