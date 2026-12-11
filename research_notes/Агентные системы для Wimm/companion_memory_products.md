# Consumer personal-AI companions: long-term memory, personal knowledge and proactivity (state as of December 2026)

Scope: Dot (New Computer), Grok, ChatGPT, Claude, Gemini, Pi, and voice-capture wearables/apps (Limitless, Bee, Friend, Plaud, Granola). Research date: 2026-12-09. Vendor statements and outsider inferences are labelled. Many 2026 events (Grok companion retirement, ChatGPT Pulse retirement, Pi Journeys) are documented mostly by secondary sources; this is flagged at each point.

Status summary (dates):
- Dot (New Computer): **shut down**. Announced 5 Sep 2025, service ended 5 Oct 2025.
- Grok 3D companions (Ani, Valentine, Mika, Rudi): **retired**. Announced July 2026, removed around 1 Sep 2026 (secondary reports). Personas survive as text in normal Grok chat.
- ChatGPT Pulse: **retired** in June 2026 (secondary reports give 17 Jun 2026) and folded into Scheduled Tasks. In late 2026 OpenAI also has a new proactive agent inside ChatGPT called "dot", unrelated to New Computer's Dot.
- Limitless (formerly Rewind): **acquired by Meta** 5 Dec 2025. Pendant sales to new customers ended, the Rewind desktop app was shut down, and service was withdrawn from the EU, UK and other regions.
- Bee: **acquired by Amazon** (announced July 2025). The product continues under Amazon.
- Pi (Inflection): founders left for Microsoft in March 2024 and usage was capped in Aug 2024. Reported consumer return with "Pi Journeys" in July 2026 (secondary).
- Friend pendant: shipping, but heavily criticised.

## Dot (New Computer): how its memory worked, its proactive messages, why it shut down, and what the founders learned

### Takeaway
Dot was the most explicit attempt at a "living history" companion. Its memory used four parallel layers: a holistic profile always in context, episodic time summaries, entity records, and procedural "how to behave in situation X" modules. The founders' main public lesson was that simple fact extraction fails and that "raw data is the source of truth": they moved away from compressed or structured memory toward real-time Q&A over raw logs. Dot was shut down in October 2025. The stated reason was diverging founder visions; outsiders also point to low traction (24.5k lifetime iOS downloads).

### Cited Findings
**Positioning and product**
- Built by New Computer (Jason Yuan, ex-Apple designer; Sam/Samantha Whitmore, engineer, ex-Kensho). Yuan called the conversation with Dot "a living history" of your life — [Fast Company](https://www.fastcompany.com/90975882/meet-dot-an-ai-companion-designed-by-an-apple-alum-here-to-help-you-live-your-best-life)
- Website launched 2023; app on the App Store June 2024 — [Body Shop case study](https://www.body-shop.co/projects/new-computer)
- Onboarding asked "getting to know you" questions (work, favourite TV show, typical Sunday) and followed up persistently. The TechCrunch reviewer found its interest "overenthusiastic", turning casual chat into interview-style questioning. Dot eventually redirected or wrapped up conversations by itself — [TechCrunch 2024](https://techcrunch.com/2024/06/21/dots-ai-really-really-wants-to-get-to-know-you)
- "Chronicles" was a subscriber-only view ($11.99/mo) for looking back over your conversations over time. Free users had a weekly message cap — [TechCrunch 2024](https://techcrunch.com/2024/06/21/dots-ai-really-really-wants-to-get-to-know-you). An App Store review complains that the message cap cut conversations off — [Fast Company launch piece](https://fastcompany.com/91142350/dot-an-ai-companion-app-designed-by-an-apple-alum-launches-in-the-app-store) (via search snippet)
- Privacy (vendor): conversation data was not sold or used for training, revenue came from subscriptions, data was encrypted at rest and in transit, and deletion was available in-app — [TechCrunch 2024](https://techcrunch.com/2024/06/21/dots-ai-really-really-wants-to-get-to-know-you)
- Pre-seed funding of $3.7M — [TechCrunch/Yahoo 2024](https://sg.finance.yahoo.com/news/dots-ai-really-really-wants-185341652.html)
- Design critique: the "living history" framing worked more like a "living journal" — [Dave Klein, On the Design of Dot](https://diklein.com/on-the-design-of-dot)

**Memory architecture (founder talk, summarised by Leverage; vendor-side but secondhand summary)**
- Four parallel memory systems (as of 2024) — [Leverage: Sam Whitmore on AI memory](https://www.leverage.to/learn/dev/ai_memory/sam):
  - *Holistic theory of mind*: a high-level view of the user's identity, values and current focus, loaded into context on **every** query and updated infrequently.
  - *Episodic*: time-based conversation summaries, rolled from daily into weekly, retrieved **only** for temporal questions ("what did we talk about last week").
  - *Entity*: records about people, places and concepts, updated on every line of conversation and retrieved by hybrid BM25 + semantic + keyword search. Scheduled "dream sequence" jobs find and merge duplicates.
  - *Procedural*: behavioural workflows (e.g. how to pick a restaurant), triggered by "situational similarity", not semantic similarity, and assembled into a "Franken-prompt".
- A router generated queries and ran them in parallel across the four stores — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)
- The first build used linked entities and JSON-schema blobs shown in a browsable UI. Users found the overlapping concepts **stressful to manage**. The team stripped most of the JSON, keeping only category labels: "a lot of the extra structure just ended up being like way too much overhead for the model to output" — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)
- "Simple fact extraction fails": items like "user has dog" lost nuance — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)
- Later direction: drop episodic and entity compression in favour of "real time q and a" over raw logs. "Raw data is the source of truth." Value is shifting to the AI's own analysis, "the record of its thoughts about you." "The perfect memory architecture doesn't exist" — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)
- Whitmore (X): memory is "not just remembering facts, its performing analysis of the facts learned — what does this information *mean* for its future behavior" — [X post](https://x.com/sjwhitmore/status/1930053753807483216)
- Structured memories carried status and date fields so Dot could answer about unfinished tasks or upcoming plans. Retrieval combined semantic search, keyword methods and metadata filters. Hume's vocal-emotion signals were added to memory context. A related talk claimed "50% higher recall" using LangSmith evaluation — [AI Engineer org page](https://ai.engineer/orgs/new-computer); talk: [YouTube](https://www.youtube.com/watch?v=6K83UXV_oK0)
- Fast Company (2023): New Computer had "rebuilt the way its memory works almost entirely". One design idea was shared digital artifacts that Dot and the user both reference — [Fast Company](https://www.fastcompany.com/90975882/meet-dot-an-ai-companion-designed-by-an-apple-alum-here-to-help-you-live-your-best-life)

**Proactivity**
- Proactive "Gifts" were a major part of the service: messages Dot sent "every now and again after thinking more about you" — [Fast Company launch piece](https://fastcompany.com/91142350/dot-an-ai-companion-app-designed-by-an-apple-alum-launches-in-the-app-store) (via search snippet)
- A procedural trigger: when the system sensed an unstated emotion or motivation, it was instructed to share an insight or probe deeper — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)

**Shutdown**
- Announced 5 Sep 2025; the app ran until 5 Oct 2025 so users could "Request your data" from Settings. Stated reason: the founders' "Northstar" diverged, "Rather than compromise either vision, we've decided to go our separate ways and wind down operations." The company claimed "hundreds of thousands" of users; Appfigures showed only 24,500 lifetime iOS downloads since June 2024, and there was no Android app. TechCrunch placed it alongside the "AI psychosis" and companion-safety scrutiny, but the company did not cite safety — [TechCrunch](https://techcrunch.com/2025/09/05/personalized-ai-companion-app-dot-is-shutting-down)
- Export was reportedly CSV only, losing the in-app context — [Tekedia](https://www.tekedia.com/ai-companion-app-dot-to-shut-down-amid-safety-concerns-founders-split-and-competitive-pressures/) (secondary, lower quality)

### Inferences
- Dot's layered design (always-on profile plus on-demand episodic/entity retrieval) is a close analogue of a "one reviewable document plus raw notes" design. The founders' late conclusion (raw logs as source of truth, derived summaries are lossy) supports keeping original notes as the evidence and the document as a derived, citable projection.
- Showing users a browsable entity graph backfired: they found it stressful. A single readable narrative may be easier to review than many fine-grained memory objects.
- Proactive "Gifts" plus an overeager interview style made Dot feel intrusive to at least one reviewer. Proactivity tied to a companion persona did not translate into scale.

### Gaps
- No primary founder post-mortem explaining what they learned beyond the memory talk. The shutdown note gives only the "diverging vision" reason.
- No primary documentation of a user-facing "about you" or memory-editing screen beyond Chronicles. Whether users could edit Dot's profile of them directly was not found.
- I did not obtain the full transcript of Whitmore's talk; details come from the Leverage summary.

## Grok (xAI): memory, companions, Tasks, voice/agent mode

### Takeaway
Grok memory (beta April 2025) is opt-in, with per-memory deletion. It is reportedly injected at conversation start as a summary rather than full recall (outsider claim). The 3D companions (Ani and others) were retired around September 2026; the personas survive as text and affection/history are said to persist on the account. Grok Tasks schedule prompts and notify the user with the result, but xAI has published little official documentation. Nothing official was found on voice-mode tools.

### Cited Findings
- Memory announced April 2025 in beta on grok.com and the iOS/Android apps, not in the EU or UK. Users can delete individual memories from the chat interface or turn memory off in privacy settings — [TechCrunch](https://techcrunch.com/2025/04/16/xai-adds-a-memory-feature-to-grok); [The Decoder](https://the-decoder.com/xai-adds-memory-feature-to-grok-chatbot-for-personalized-responses/)
- eWeek: xAI framed granular, transparent control over individual memories as its difference from ChatGPT — [eWeek](https://www.eweek.com/de/news/grok-can-remember-conversations-now/)
- Outsider claims: memory is stored outside the context window and injected at the start of a conversation — [Suprmind](https://suprmind.ai/hub/grok/grok-features/); cross-session depth relies on a summary system rather than full recall — [Pocket Animus](https://pocketanimus.com/guides/grok-ani-app/). Both are third-party blogs.
- Companions: xAI (via @grok on X): "The 3D animated Companions (Ani, Valentine, Mika, Rudi) were a scoped iOS experiment. We're retiring only that visual/animation layer to focus on core Grok: stronger persistent memory, deeper chats, reliable voice continuity…" Personas carry over as text in regular chat — [Grok on X](https://x.com/grok/status/2081164727808340300)
- Blog reporting on the retirement: the statement is dated 24 Jul 2026 and removal around 1 Sep 2026, rolled out per account. Official position: "nothing is deleted"; chat history and **affection levels** stay on the account. Lost: the 3D model, lip sync and low-latency voice banter. There is no real memory export. The avatars moved to a separate 18+ app, "Animates" (Animation Inc), with no account link, so memories do not transfer. At launch, downloads rose 40% but revenue only 9% (Appfigures via TechCrunch) — [RoboRhythms](https://www.roborhythms.com/grok-companions-discontinued/); [AI Companion Guides](https://aicompanionguides.com/blog/grok-companion-mode-2026-update/) (secondary blogs)
- Grok Tasks: a sidebar panel on grok.com runs a prompt on a schedule and emails or push-notifies the result. Leaked code showed once/daily/weekly/monthly/yearly schedules. Reported limits conflict (e.g. "three recurring + ten occasional" on SuperGrok) — [Trakkr](https://www.trakkr.ai/article/grok-reminders); [TestingCatalog](https://testingcatalog.com/grok-set-to-gain-tasks-feature-for-periodical-execution); a reported rebrand to "Grok Automations" is unconfirmed — [Crypto Briefing](https://cryptobriefing.com/xai-grok-automations-skills-model-selector/)
- Paid voice time was reportedly cut to about 30–60 minutes a day before the companion retirement (blog claim) — [RoboRhythms](https://www.roborhythms.com/grok-companions-discontinued/)

### Inferences
- xAI's own retirement note names "stronger persistent memory" and "voice continuity" as the core value. Even a companion-first vendor concluded that the persona and avatar layer matters less than memory continuity.
- Companion "affection levels" are a hidden, gamified relationship state rather than user-reviewable knowledge. This is a pattern to avoid for a factual personal record.

### Gaps
- No official xAI documentation found for Grok Tasks or for the tools exposed in Grok voice/agent mode. All Tasks details are from leaks and third-party sites.
- No official description of the format of Grok's memory, its write path, or whether users can view a list of memories, beyond deleting individual ones.

## ChatGPT: two-layer memory, context injection, Tasks, Pulse, dot, user controls

### Takeaway
ChatGPT has (1) "saved memories", discrete facts mostly written by the model itself, and (2) "reference chat history", an opaque, continually updated summary. Reverse engineering suggests both are injected as plain text blocks with no RAG over history. Users see only a "memory summary" that is "not a complete list", and correct it through a Sources panel. Pulse (nightly proactive research cards, Sep 2025) was retired in June 2026 in favour of Scheduled Tasks. By late 2026 OpenAI ships "dot", a proactive background agent inside ChatGPT with its own separate memory.

### Cited Findings
**Official (OpenAI Help Center, current page)**
- "Saved memories are stored separately from chat history." Saved memories come from requests ("remember…") or ChatGPT saving useful context on its own. Reference chat history uses relevant past conversations, and "what it draws from can change as ChatGPT updates what is useful" — [OpenAI Memory FAQ](https://help.openai.com/en/articles/8590148-memory-faq)
- "Improved Memory continually updates a broader summary of context, while legacy saved memories use a list of individual items." — [Memory FAQ](https://help.openai.com/en/articles/8590148-memory-faq)
- Controls: Settings > Personalization > Memory shows a **memory summary**, "a high-level view, not a complete list". Users can type corrections, choose "Don't mention this again" (the source is not deleted), or "Delete and turn off memory". A **Sources** panel under a response shows what influenced it; from there a user can correct, delete a saved memory or referenced chat, or mark a source relevant or not relevant. Deleting a memory does not delete the chats where it was said; deletions take time to propagate, and deleted memories may be kept in logs for up to 30 days. Depending on plan, controls include automatic prioritisation, search, sorting and version history — [Memory FAQ](https://help.openai.com/en/articles/8590148-memory-faq)
- Temporary chats neither create nor use memories. "Project-only memory" limits referencing to one project — [Memory FAQ](https://help.openai.com/en/articles/8590148-memory-faq)

**Outsider analyses**
- Manthan Gupta's reverse engineering (Dec 2025; explicitly unofficial) found four context layers: (1) session metadata (device, approximate location, plan, usage patterns) injected once per session and not stored; (2) user memory as discrete facts in separate blocks (33 facts in his account); (3) a "recent conversations summary" of about 15 items covering **user messages only**, a "rough map"; (4) full current-session messages, with the oldest dropped at the token cap. No vector DB and no RAG over history; the trade-off is detail for latency and tokens. Memories are written and deleted by a dedicated tool — [Gupta](https://manthanguptaa.in/posts/chatgpt_memory/) via [GIGAZINE](https://www.gigazine.net/gsc_news/en/20251226-reverse-engineered-chatgpt-memory-system)
- Earlier write-ups: saved facts sit in the system prompt and topic summaries are sent with every turn, while deeper chat-history retrieval stays opaque — [goldandrabbit](https://goldandrabbit.github.io/2025/04/10/How%20ChatGPT%20Memory%20Works); [j0lian](https://j0lian.substack.com/p/field-notes-from-working-with-a-semi)
- Academic audit (WWW 2026, 2,050 memory entries from 80 users): **96% of memories were created unilaterally by ChatGPT; only 4% followed an explicit user request**. 77% were directly stated or paraphrased, 14% inferred, 5% weakly supported and 4% unsupported (LLM judge). 28% contain GDPR personal data and 7% special-category data (health is 61% of that); 91% of participants had personal data stored and 54% special-category data. 52% of memories encode mental states (desires 73%, intentions 16%, emotions 14%) — [arXiv 2602.01450](https://arxiv.org/html/2602.01450). This contradicts Gupta's statement that facts come from user requests rather than model inference.
- Security: memories persist across chats and can be planted by prompt injection from untrusted web content — [Learn Prompting](https://learnprompting.org/blog/prompt-injection-hacking-chatgpt-memories) (lower-rigour source)

**Proactivity: Tasks, Pulse, dot**
- Pulse (preview for Pro on mobile, Sep 2025): each night it reviewed memory, chat history and feedback, and the next day delivered visual cards with follow-up questions. Steered with "curate" and thumbs up/down. Gmail and Calendar were optional, off by default, and read in the background if enabled. Memory had to be on — [OpenAI: Introducing ChatGPT Pulse](https://openai.com/index/introducing-chatgpt-pulse/); [Tom's Guide](https://www.tomsguide.com/ai/chatgpt-pulse-is-here-now-ai-starts-the-chat-and-curates-your-feed)
- Pulse retirement: the help page (as indexed) said "We're retiring Pulse in the next 14 days, but you can keep getting daily updates", moving proactive updates into scheduled tasks. OpenAI's stated rationale: proactive experiences are most useful when "personalized, action-oriented, and steerable" — search-result snippet of [OpenAI Help: ChatGPT Pulse](https://help.openai.com/en/articles/12293630-chatgpt-pulse) (the page now returns 404, so it could not be verified directly)
- Secondary reports put the retirement at 17 Jun 2026, replaced by a "Scheduled" page that also does web monitoring and notifies only when the model judges a change significant. Reported at most hourly, auto-pausing after inactivity, with conflicting caps on active tasks — [TechJack Solutions](https://techjacksolutions.com/ai-brief/agentic-ai-news-openai-launches-scheduled-tasks-in-chatgpt-a/); [AI Insiders](https://aiinsiders.net/article/openai-retires-chatgpt-pulse-unifies-tasks-into-one-hub) (secondary)
- OpenAI "dot" (late 2026): "a proactive assistant in ChatGPT" with its own cloud computer that keeps working between conversations. It researches in the background, suggests help and runs reminders and recurring tasks (example: reviews your calendar each morning). It receives ChatGPT memories and **creates its own, separate memories, including from connected apps**. These are reviewed only through the dot itself or by deleting it. Controls: pause, disconnect apps (already-obtained info is not deleted), turn off texting, custom instructions for when it must ask approval. Enterprise admins cannot turn off proactive research separately. Available on Plus and Pro; Enterprise preview through 18 Nov 2026 — [OpenAI Help: Getting started with your dot](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)

### Inferences
- The dominant big-vendor pattern is summary/profile injection rather than retrieval. Users review a lossy summary, not the actual stored items, and the model writes almost all entries itself (96%). That is the opposite of a user-reviewable, source-cited document.
- OpenAI's correction path is per-answer ("Sources" under a response, mark relevant or not relevant) rather than editing a canonical record. This acknowledges that users notice wrong memories at the point of use.
- Pulse lasted about 9 months. The replacement is user-defined schedules: OpenAI moved from push-everything-you-might-like to steerable, user-configured proactivity.

### Gaps
- No official OpenAI technical description of how chat-history insights are generated, stored or ranked; the reverse engineering is single-author and behavioural.
- No published OpenAI usage numbers for Pulse or a stated reason beyond the help-page line. Exact Scheduled Tasks limits conflict across secondary sources.

## Claude and Gemini memory (plus Pi): file/summary vs retrieval; what is published

### Takeaway
Claude has two separate mechanisms. *Memory* is a user-visible, editable set of topic notes that Claude writes during chats and periodically consolidates. *Chat search* is RAG over past chats, shown as a visible tool call with citations to the source chats. Gemini's "memory" (formerly "past chats" / Personal context, part of "Personal Intelligence") learns from chats and connected Google apps. Google documents no viewable list of what it knows: correction is by chatting or deleting chats, and users check use by asking "Did you use any info from past chats?". Pi reportedly added memory and agentic reminders in 2026 (thin sourcing).

### Cited Findings
**Claude (Anthropic support, current page)**
- Memory is saved "as individual topics during chats, rather than summarizing conversations after they end", either automatically or when the user says "remember this". On Pro, Max and Ultra, Claude periodically reviews memory in the background: it links related notes, merges duplicates and moves outdated lines under a **History** heading "without adding new facts". Removed lines are kept up to 30 days — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md)
- Legacy form (some Team/Enterprise orgs): a single synthesised memory summary of non-project chats, updated every 24 hours, with deleted chats removed — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md)
- Viewing and editing: Settings > Your Claude > "Manage" lists topics; users can open, edit or delete any topic, or tell Claude in chat what to remember, change or forget — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md)
- Each project has its own memory (plus account memory unless "Use account memory" is off). Incognito chats are not saved or searched. Memory can be turned off per chat. **Sensitive topics (health, politics) are not stored by default** (opt-in). Memory import/export with other assistants is experimental — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md)
- Chat search "uses retrieval-augmented generation (RAG) and appears as a tool call in the conversation", with citations to the original chats; it is on by default on paid plans — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md). At launch (Aug 2025) press reported it worked only when explicitly asked — [Engadget](https://engadget.com/ai/claude-can-now-reference-past-chats-if-you-want-it-to-211806343.html); memory expanded to subscribers in Oct 2025 — [Axios](https://www.axios.com/2025/10/23/anthropic-claude-memory-subscribers)

**Gemini (Google support/blog)**
- Gemini "can learn from your chats to understand more about you and your world". With memory on it may suggest next steps for a project or offer to plan a trip you mentioned. No viewable list of learned items is described. To correct, delete chats in activity, correct Gemini in chat, or ask "Did you use any info from past chats?". Google says it "might not always get it right". Requires 18+, a personal account and Keep Activity on. Not available in Live chats. Removing connected-app info requires both deleting chats and disconnecting the app, and changes can take days — [Google support](https://support.google.com/gemini/answer/16598469?hl=en-GB)
- Separate "saved info": facts added by hand or by asking Gemini to remember — [Google support: Save info](https://support.google.com/gemini/answer/16413516)
- Personal Intelligence also draws on Gmail, Photos, Search history and past chats when granted. "Past chats" was renamed "memory" (dated March 2026 by a third-party guide). At its 2025 launch the past-chats toggle was on by default — [Google blog](https://blog.google/products/gemini/temporary-chats-privacy-controls/); [9to5Google](https://9to5google.com/2025/08/13/gemini-personal-context/); [Bluehost guide](https://www.bluehost.com/blog/google-gemini-memory-feature/) (third-party)

**Pi (Inflection)**
- After Microsoft hired the founders (Mar 2024), Inflection capped Pi usage and pivoted to enterprise (Aug 2024) — [TechCrunch](https://techcrunch.com/2024/08/26/five-months-after-microsoft-hired-its-founders-inflection-adds-usage-caps-to-pi); [Axios](https://www.axios.com/2024/08/26/inflection-pi-ai-chatbot-enterprise)
- Reported 2026 return: "Pi Journeys" plus a Pi update "adding improved voice, memory, and new agentic tools for reminders, to-do lists, and shopping" — [VentureBeat](https://venturebeat.com/ai/inflection-ai-returns-to-consumer-market-with-pi-journeys-after-microsoft-upheaval/) (dated July 2026 per a secondary post; the article was not fetched)

### Inferences
- Of the big assistants, Claude's current design is closest to a reviewable document: plain-language topic notes, user-editable, consolidated by background jobs that may not add facts, outdated lines moved to a History section rather than deleted, and retrieval of past chats shown with citations. Gemini and ChatGPT are more opaque.
- "Don't store sensitive categories by default" (Claude) is a concrete answer to the arXiv finding that 54% of ChatGPT users had special-category data in memory.

### Gaps
- No public Anthropic or Google technical paper on memory-write prompts, ranking or injection format. No reverse-engineering of Gemini found beyond a low-quality Medium post (not used).
- Pi's current memory design is undocumented in sources found.

## Wearables and voice capture: from continuous transcript to summaries, to-dos and memory; user complaints

### Takeaway
Wearables share one pipeline: continuous capture → transcript (often with raw audio discarded) → per-conversation summaries → extracted "facts about you" and suggested to-dos → daily recaps or insights, plus "Ask" Q&A over lifelogs. The recurring failures are false facts from ambient media (TV, TikTok, music taken as the wearer's life), no way to verify without the audio, social and privacy backlash, and noise. Consolidation followed: Meta bought Limitless (Dec 2025) and Amazon bought Bee (2025).

### Cited Findings
**Bee (Amazon)**
- Amazon announced the acquisition in July 2025 (terms undisclosed; joining Panos Panay's devices group). Bee summarises conversations, suggests to-dos, creates voice notes and builds searchable personal memories. Raw audio is deleted after real-time processing; transcripts and derived data stay until the user deletes them — [TechCrunch](https://techcrunch.com/2025/07/22/amazon-acquires-bee-the-ai-wearable-that-records-everything-you-say/); [Engadget](https://engadget.com/ai/amazon-is-acquiring-an-ai-wearable-that-listens-to-everything-you-do-221103233.html)
- The Verge's month-long review (Victoria Song, 2025) found Bee turned nearby TV, TikTok and music into supposed facts about the wearer. Facts were presented "Tinder-style" for swipe accept/reject. The CEO promised "liveness detection" — secondary summaries: [Futurism](https://futurism.com/ai-gadget-records-life); [VICE](https://vice.com/en/article/this-ai-memory-device-records-your-life-and-gets-most-of-it-wrong) (original: theverge.com/reviews/627056/bee-review-ai-wearable, not fetched)
- Hands-on with the Amazon-era Bee (Jan 2026): recordings are split into colour-coded sections with per-section summaries, and tapping one shows its transcript. A "facts" section stores information about the user, which the user confirms or adds to. "Grow" offers insights; another view looks back at past days' memories. It suggests follow-ups (e.g. connect on LinkedIn after a meeting). Speaker labelling is limited. **Audio is discarded after transcription, so accuracy cannot be checked against the recording.** A green recording light is on and users are expected to ask before recording — [TechCrunch 2026](https://techcrunch.com/2026/01/12/hands-on-with-bee-amazons-latest-ai-wearable)
- 2026: Amazon devices can listen to conversations and suggest things to buy, opt-in (headline only; article blocked) — [GeekWire](https://www.geekwire.com/2026/amazons-new-ai-devices-can-listen-to-conversations-and-suggest-things-to-buy-if-you-opt-in/)

**Limitless (formerly Rewind; Meta)**
- Meta acquired Limitless on 5 Dec 2025 and moved the team into Reality Labs. Pendant sales to new customers ended. Existing owners moved to a free unlimited plan and were supported "at least a year", but had to accept new privacy terms or export and delete their data. Rewind desktop capture was shut down and service left the EU, UK and other regions — [TechCrunch](https://www.techcrunch.com/2025/12/05/meta-acquires-ai-device-startup-limitless/); [Neowin](https://www.neowin.net/news/meta-acquires-ai-startup-limitless-ending-sales-of-its-popular-pendant-wearable)
- Features: "Ask" queries over recorded conversations (lifelogs); daily notifications with recaps and unfinished tasks. One reviewer says the pattern-spotting feedback "can make lunch feel like a quarterly review". Accuracy drops in noise or crosstalk. "Consent Mode" records new voices only after hearing them agree — [fast.io review](https://fast.io/resources/limitless-ai-review-2026/); [ZDNet/SmartPlanet citing The Verge](https://www.smartplanet.com/article/limitless-99-ai-wearable-to-promises-to-remember-your-meetings-and-well-everything-else/) (secondary)

**Friend**
- Wired's "I Hate My Friend" (Kylie Robison, Boone Ashworth): wearing it made the reviewer unwelcome at social gatherings. The device lost its memory mid-conversation and greeted the user as if meeting for the first time. Fortune: the onboarding reads like "a surveillance waiver"; the founder "lobotomized" its personality after complaints; the reviewer had to repeat themselves two or three times — [CO/AI on Wired](https://getcoai.com/news/wired-tested-the-129-ai-necklace-that-alienates-users-and-fails-technically); [Fortune](https://fortune.com/2025/10/03/friend-ai-necklace-review-avi-schiffmann/)
- Founder: recordings are encrypted, and data is gone if the device is destroyed — [Fortune](https://fortune.com/2025/10/03/friend-ai-necklace-review-avi-schiffmann/); the device became a symbol of AI backlash (subway ads) — [WRAL](https://www.wral.com/how-this-tiny-device-became-a-symbol-for-the-backlash-against-ai/22249314/)

**Granola and Plaud (meeting capture)**
- Granola organises notes around people and companies. Its July 2026 update rebuilt Chat as agentic, with **inline citations** to the meeting where something was said, and "Recipes" (saved prompts) — [Granola updates](https://granola.ai/updates); [Granola blog: recall across meetings](https://www.granola.ai/blog/recall-what-was-said-across-meetings)
- Plaud: capture → transcribe → summarise → one archive; no people-level memory found — [Plaud comparison](https://www.plaud.ai/blogs/articles/granola-vs-tactiq) (vendor)

### Inferences
- Discarding audio (Bee) removes the user's ability to verify a "fact". Keeping originals and citing them is a direct fix for the top wearable complaint.
- Ambient-media contamination shows that extraction must check who is speaking and whether it is real conversation. A swipe-to-confirm facts UI is one correction pattern but was judged poorly implemented.
- Daily insight or "coaching" pushes are a weak point ("quarterly review" lunch). Recaps of unfinished tasks were the proactive output reviewers found useful.

### Gaps
- No primary Verge text fetched for Bee or Limitless. Limitless's post-acquisition end-of-service date (around Dec 2026) is unconfirmed.
- No published data on how Bee or Limitless rank or deduplicate extracted facts.

## Across products: visible vs hidden memory, summary vs retrieval, correcting wrong memories, what users value

### Takeaway
The products split into (a) opaque profile or summary injection (ChatGPT chat history, Gemini, Grok, OpenAI dot's separate memory) and (b) user-visible, editable records (Claude topics, ChatGPT saved-memory list, Bee facts). Retrieval with visible citations is now standard for Q&A over history (Claude chat search, Granola). Correction is mostly conversational or per-answer; only Claude documents consolidation rules (no new facts, outdated lines kept under History). Proactive "push" features with weak steering were cut back (Pulse → Scheduled Tasks; Dot's Gifts died with Dot), while scheduled, user-defined proactivity survived (ChatGPT Scheduled, Grok Tasks, OpenAI dot's recurring tasks).

### Cited Findings
- Hidden-by-design: ChatGPT's memory summary is "not a complete list"; chat-history use is adjustable only via Sources — [OpenAI Memory FAQ](https://help.openai.com/en/articles/8590148-memory-faq). Gemini has no documented list of what it learned — [Google support](https://support.google.com/gemini/answer/16598469?hl=en-GB). OpenAI dot's memories are separate and reviewed only via the dot or by deleting it — [OpenAI dot help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- Visible and editable: Claude topic list with consolidation into a History heading — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md); Bee facts confirm/add — [TechCrunch 2026](https://techcrunch.com/2026/01/12/hands-on-with-bee-amazons-latest-ai-wearable); Grok per-memory delete — [The Decoder](https://the-decoder.com/xai-adds-memory-feature-to-grok-chatbot-for-personalized-responses/)
- Too much visible structure also fails: Dot's browsable entity/JSON UI stressed users — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)
- Model-authored memory dominates (96% in ChatGPT) and frequently holds sensitive data — [arXiv 2602.01450](https://arxiv.org/html/2602.01450)
- Summary vs retrieval: ChatGPT is summary/injection per reverse engineering — [Gupta](https://manthanguptaa.in/posts/chatgpt_memory/); Claude chat search is explicit RAG with citations — [Claude support](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context.md); Dot moved from compressed memories toward Q&A over raw logs — [Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)
- OpenAI's stated lesson on proactivity: useful when "personalized, action-oriented, and steerable" — [OpenAI Help: Pulse](https://help.openai.com/en/articles/12293630-chatgpt-pulse) (snippet; page now 404)
- Companion-tier signals: Grok companions drove downloads (+40%) more than revenue (+9%) and were retired, with xAI naming memory and voice continuity as the core — [RoboRhythms](https://www.roborhythms.com/grok-companions-discontinued/); [Grok on X](https://x.com/grok/status/2081164727808340300). Dot claimed "hundreds of thousands" of users against 24.5k iOS downloads — [TechCrunch](https://techcrunch.com/2025/09/05/personalized-ai-companion-app-dot-is-shutting-down)

### Inferences
- Patterns to copy: raw originals as source of truth plus a derived, reviewable record (Dot's lesson, Bee's failure); citations back to the source chat or meeting on recall (Claude, Granola); consolidation that may merge but not invent, with outdated statements moved to history rather than deleted (Claude); sensitive categories excluded by default (Claude); per-answer "what influenced this" with mark not relevant (ChatGPT Sources); scheduled, user-defined proactive jobs rather than open-ended push (Pulse → Scheduled).
- Patterns to avoid: unilateral model-written memory the user cannot fully see (ChatGPT chat history, Gemini, OpenAI dot's separate store); facts extracted from ambient audio without speaker or liveness checks (Bee); discarding the audio that would prove a fact; gamified hidden relationship state (Grok affection); interview-style eagerness and unrequested "insight" pushes (Dot, Limitless "quarterly review" lunch).
- Evidence of what users value is mostly indirect (retirements, download vs revenue numbers, reviews). Continuity of memory and recall with sources outlived persona, avatar and push-feed features.

### Gaps
- No vendor-published quantitative study of which memory features users value or how often they correct memories. The arXiv paper measures content, not user attitudes.
- No found evaluation comparing summary-injection with retrieval accuracy in consumer products.
