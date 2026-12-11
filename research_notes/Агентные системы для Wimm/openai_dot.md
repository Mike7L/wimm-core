# OpenAI dots (proactive background agents in ChatGPT), as of 2026-12-09

Naming: the product is **"dots"** (lower case, plural; one agent is "a dot" / "your dot"; default handle `@yourname-dot`). It is not New Computer's "Dot" app. Coverage also writes "Dots". Sources were read on 2026-12-09. Primary sources are the OpenAI announcement pages and the help center. Labels used below: **[vendor]** marks OpenAI's own statements, **[outsider]** marks press, blogs and forum posts.

## What it is, launch, availability, relation to Pulse / Scheduled Tasks / Agent / memory

### Takeaway
dots are always-on personal agents inside ChatGPT, each with its own cloud computer and browser, persistent memory, 4,000–10,000+ plugins, and background "proactive research". Timeline:
- 29 Sep 2026: launched for Pro and Business Premium.
- 18 Nov 2026: on by default for Enterprise unless an admin opts out.
- 2 Dec 2026: Plus worldwide and the EEA/UK/CH.
- 8 Dec 2026: email address added.

OpenAI's own pages never mention Pulse or agent mode [corrected: the dots pages never mention Pulse, but OpenAI's release notes of 17 Jun 2026 do announce the Pulse sunset]. dots inherit ChatGPT memory but also write their own separate memory store.

### Cited Findings
- [vendor] Announced 29 Sep 2026 as "always-on agents in ChatGPT that can take on ongoing work"; during launch, dots usage was temporarily excluded from plan allowances — [ChatGPT release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)
- [vendor] Launch rollout: Pro and Business Premium in "eligible markets". Enterprise, Edu and Healthcare got a beta once a workspace admin enabled it. Surfaces at launch: ChatGPT desktop, web and mobile, plus Slack and Teams. Specialist dots were in "focused enterprise pilots" — [OpenAI: Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] What a dot is: a personal agent with "its own cloud computer". It can connect to 4,000+ apps through plugins, can "work toward goals 24/7", and can run several projects at once. The user can open the dot's computer at any time to inspect its work — [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Models:
  - at launch, GPT-6 Astra;
  - from the 3 Nov 2026 update, different models for different parts of the work, including GPT-6.1 Terra.

  [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Expansion on 2 Dec 2026:
  - globally on Plus, Pro, Business Standard and Business Premium;
  - "enabled by default on ChatGPT Enterprise";
  - expanding to the EEA, UK and Switzerland;
  - a new dots Privacy Center;
  - ChatGPT Wallet (US, Plus and Pro), login via a 1Password vault or ChatGPT Password Manager, and an Activity view.

  [OpenAI: Bringing dots to more people in ChatGPT](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)
- [vendor] Eligibility per the help center:
  - Plus and Pro users aged 18+ in supported regions, including the EEA, UK and CH;
  - Business seats: one personal dot each;
  - Enterprise, Edu and Healthcare: admin preview until 18 Nov 2026, then on by default unless an admin opts out;
  - not available for workspaces with UAE data or inference residency;
  - platforms: chatgpt.com/dots, the desktop app (including Windows), and the iOS and Android apps; **mobile web is not supported**.

  [Help: Getting started with your dot](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Dated release-note entries:
  - 28 Oct 2026: texting beta, US Pro only;
  - 13 Nov 2026: Wallet in dots for US Pro users aged 18+;
  - 19 Nov 2026: "Your dot has its own tab" in the new mobile app;
  - 8 Dec 2026: "You can now give your dot its own email address and send it tasks from your inbox".

  [Release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)
- [vendor] Pricing and limits:
  - the first dot is included in Pro and Business Premium, with "extended limits for the first month";
  - future plans will let users add more dots and scale each one's speed or monthly work volume;
  - "Conversations with your dot don't count toward ChatGPT usage limits", but Codex and ChatGPT Work tasks the dot starts do count;
  - Plus has a daily work limit that is "temporarily raised and may decrease" [corrected: the help page says it was "temporarily raised" and "may go down in the future"]. At the limit the user can still chat but cannot start new tasks in other threads;
  - Enterprise is free through 13 Jan 2027 and billed from 14 Jan 2027 at flat rates by work type.

  Sources: [Introducing dots](https://openai.com/index/introducing-dots/); [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Relation to Scheduled Tasks: a user schedules reminders and recurring checks by asking the dot. Scheduled runs appear in the dot's conversation and also in ChatGPT's general "Scheduled" section, where the user can review them, change schedules and adjust completion notifications. Deleting a dot does **not** stop its scheduled tasks; they must be stopped by hand — [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Scheduled Tasks themselves:
  - 9 Jul 2026: Work can run "Scheduled Tasks that run once, repeat on a schedule" and monitor for changes;
  - 25 Aug 2026: "Free users can create up to three active scheduled tasks"; Free and Go users cannot create webhook-triggered tasks.

  [Release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)
- [outsider] Pulse retirement:
  - OpenAI retired ChatGPT Pulse in June 2026 and replaced it with Scheduled Tasks (time-of-day windows morning/afternoon/evening, a Scheduled page, pause/resume/edit/delete);
  - Digit (updated 18 Jun 2026) reports a removal 14 days after the announcement and quotes OpenAI: "Proactive work remains an important part of making ChatGPT more useful."

  Sources: [Digit](https://www.digit.in/news/general/openai-is-retiring-chatgpt-pulse-and-replacing-it-with-scheduled-tasks-here-is-why.html/amp/); [ai-tldr (17 Jun date)](https://ai-tldr.dev/releases/openai-chatgpt-scheduled-tasks-hub-jun17/)

  [corrected: there is a primary source. The ChatGPT release notes entry of 17 Jun 2026 ("Scheduled tasks in ChatGPT") says "Pulse is being sunset as proactive updates move into scheduled tasks" and that Pro users keep access for 14 days from that date, so removal falls around 1 Jul 2026 — [Release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)]
- [outsider] Unverified Scheduled Tasks limits: tasks run at most once per hour, may auto-pause after inactivity, and web monitoring notifies only on "significant" change. These come only from aggregators — [AI Weekly](https://aiweekly.co/alerts/openai-brings-scheduled-tasks-and-web-monitoring-to-chatgpt)
- [vendor] Neither "Introducing dots" nor "Bringing dots to more people" mentions Pulse, Tasks or agent mode — [Introducing dots](https://openai.com/index/introducing-dots/); [Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)
- [vendor] Specialist dots (enterprise preview):
  - each has its own identity, credentials and system access;
  - tested internally for procurement, invoice processing, email marketing, customer support and contracting;
  - integrate with Microsoft Agent 365 governance.

  [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Salesforce partnership: teams assign dots work via ChatGPT or Slack, and dots use Salesforce data for follow-ups — [OpenAI: Salesforce partnership](https://openai.com/index/expanding-our-salesforce-partnership/)

### Inferences
- In practice dots absorbed the proactive slot that Pulse had. Pulse pushed a daily briefing; dots are an addressable agent that also does background work. Scheduled Tasks remain the generic timer layer underneath, which dots create and share.
- Coding-agent infrastructure is being reused for consumer use: Codex and Work tasks, a cloud computer, local skills. Mezha's headline ("turns coding-agent technology into an always-on assistant") says the same; that piece was not read in full.

### Gaps
- I found no OpenAI primary announcement of the Pulse retirement. The exact date (≈ mid/late June 2026) rests on secondary sources whose dates are inconsistent. [refuted: the ChatGPT release notes carry it, dated 17 Jun 2026, with a 14-day grace period for Pro users.]
- No official statement says whether dots replaced agent mode, or whether agent mode still exists as a separate product.
- The Plus daily work limit has no published number.

## Memory: what dots remember, where, user control

### Takeaway
A dot has **two memory layers**. It reads the user's ChatGPT memories, and it writes its own "notes to itself", including memories formed from connected-app data it reviews proactively. The user cannot view, edit or delete individual dot notes. The only stated way to erase them is to delete the whole dot. Disconnecting an app does not erase what the dot already learned from it.

### Cited Findings
- [vendor] "The dot receives memories from ChatGPT and creates its own, including from connected apps." Under Customize → Memory on mobile the user sees the shared ChatGPT memory settings, which "do not necessarily change notes the dot has already saved". [corrected wording: the page says the dot "receives memories from ChatGPT and can create its own memories, including from connected apps", and "changing those settings doesn't necessarily change notes your dot has already saved"; meaning unchanged.] Deleting the dot is the only stated way to delete its own saved memories — [Help: Getting started with your dot](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] "The dot can review connected data proactively and form memories from it." "Disconnecting an app does not delete data the dot already obtained" [corrected wording: the page says "Your dot can also review that information proactively and form memories from it, even when you haven't asked a specific question about it" and "Disconnecting an app does not delete information your dot has already obtained from it"; meaning unchanged.] — [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Deleting a dot:
  - it starts deletion of the dot's own memories and cannot be undone;
  - the main conversation is archived and cannot be continued;
  - a new dot does not restore the old context;
  - pausing deletes nothing;
  - turning off texting deletes neither conversations nor memories.

  [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Dots "learn from feedback" and keep "notes to itself", which the page says are not trained on directly. Context carries across ChatGPT, Slack and Teams — [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Ordinary ChatGPT memories are managed under Settings → Personalization → Manage Memory (view, delete one, clear all). "Deleting a chat does not automatically delete a memory saved from it" — [Help: Privacy Center in ChatGPT](https://help.openai.com/en/articles/20001488-privacy-center-in-chatgpt)
- [vendor] The general ChatGPT Privacy Center launched 21 Sep 2026 and covers "chat privacy, memory, personalization, data use". Its help article does not mention dots — [Release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes); [Privacy Center help](https://help.openai.com/en/articles/20001488-privacy-center-in-chatgpt)
- [vendor] Training: on personal plans the user controls whether dot conversations are used for training. Business, Enterprise and Edu content is not used by default — [Introducing dots](https://openai.com/index/introducing-dots/); [Dots for Business](https://openai.com/business/dots/)
- [outsider] Reviewers repeat the criticism that individual memories cannot be viewed, modified or deleted: [eesel review](https://www.eesel.ai/blog/openai-dots-review); [Syntax Dispatch](https://www.syntaxdispatch.com/blog/openai-dots-review); [DEV: practitioners' skepticism](https://dev.to/max_quimby/openai-shipped-dots-practitioners-shipped-skepticism-23if)

### Inferences
- The dot's memory is an opaque, vendor-held store. There is no reviewable projection of it, which is exactly the property critics attack.
- A design that keeps memory as plain, user-readable and editable files with source links answers the most-cited dots criticism directly.
- The "notes to itself" are themselves notes. The issue is visibility and editability, not the format.

### Gaps
- No source says where dot memories are stored, how long they are kept, or whether they are embedded or indexed.
- The new "dots Privacy Center" (2 Dec 2026) is announced, but I found no help article describing its memory controls. It may add controls not captured here.

## Proactivity: triggers, cadence, silence, channels, controls

### Takeaway
Proactivity comes from three sources:
- background "proactive research" whenever the dot is idle, over connected apps through read-only tools;
- schedules and recurring checks the user requests;
- events seen in connected data, such as Slack bugs, bills, prices and follow-ups.

The dot messages the user with progress, questions and decisions. OpenAI publishes no cadence, quiet hours, snooze or frequency setting. The controls are: pause the whole dot, pause or edit individual scheduled tasks, revoke apps, turn off texting, and give instructions in conversation. Enterprise admins cannot turn off proactive research separately.

### Cited Findings
- [vendor] When idle, dots do "proactive research" in the background through read-only tools that cannot send messages, change app content, or control the browser or computer. Example triggers: a bug in Slack, accumulating customer feedback, a new design arriving; dots may act "before you even think to ask". They message the user with progress, questions or decisions — [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Dots monitor recurring bills, purchase prices, listings, schedules and follow-ups and flag issues before the user asks. OpenAI says they are now "better at knowing when to follow through and when to check in" — [Bringing dots to more people](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)
- [vendor] Business examples of standing duties: a morning brief, a Monday weekly plan, flagging suspicious links, tracking follow-ups — [Dots for Business](https://openai.com/business/dots/)
- [vendor] Controls documented in the help center:
  - scheduled checks are created by asking the dot;
  - pause or resume per task via "…" in Activity;
  - the "Scheduled" section adjusts completion notifications;
  - "Pause" stops the whole dot, but separate Work/Codex tasks and independent scheduled tasks may keep running;
  - "Enterprise admins cannot turn off proactive research separately";
  - no default frequency, quiet hours, snooze or proactivity toggle is documented.

  [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Channels:
  - ChatGPT (desktop, web, iOS, Android) and Slack;
  - voice calls in ChatGPT or Apple CarPlay;
  - iMessage/RCS texting for eligible Pro users;
  - email address from 8 Dec 2026;
  - "in-meeting help" in development.

  [Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/); [Release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)
- [vendor] Texting beta:
  - limited Pro users in the US, Canada and Mexico; iMessage or RCS only, no SMS;
  - texts go through the vendor Linq and are **not end-to-end encrypted**; OpenAI stores them as dot conversations;
  - "STOP" or Texting → Turn off texting ends it.

  [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Activity view: shows ongoing tasks and background monitoring, and lets the user review results, delete tasks and redirect the dot — [Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/); [Introducing dots](https://openai.com/index/introducing-dots/)

### Inferences
- OpenAI makes the dot's own judgment the main filter for "when to check in", with no user-visible rate limit. The only stated improvement is a model-quality claim. Wimm's "never interrupts on its own" rule plus check-ins that may stay silent are stricter by design.
- Splitting idle background work (read-only) from acting (gated) is the main structural safety idea. It matches a read-only voice assistant.

### Gaps
- No published number of proactive messages per day, no quiet hours, no notification-channel preference, and no documented mechanism for staying silent.
- No data on how often proactive messages were judged useful or noisy.

## Tools, connectors, actions, approvals

### Takeaway
A dot has:
- a cloud computer and browser;
- optional access to the user's laptop (off by default);
- connected apps: email and calendar from Google, Microsoft or iCloud, Google Drive, Slack, and 4,000–10,000+ plugins;
- Codex and Work tasks;
- Wallet and password-manager logins.

Actions are gated by built-in rules, user "Custom Instructions/Rules" (allow, require approval, block) and a separate **Auto-review** agent that the dot cannot override. Purchases and logins always need approval. Sensitive actions such as password changes always stay with the user.

### Cited Findings
- [vendor] Cloud computer and laptop access:
  - each dot uses its own cloud computer and browser, and the user can "Take over/Take control" and "Return control";
  - local computer access is **off by default**; it is granted via the desktop app ("Allow access") and revoked with "Revoke access";
  - with local access the dot can use local skills, start Work/Codex tasks and use the local browser when the cloud browser is blocked.

  [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] Connections: email and calendar (Google, Microsoft, iCloud), Google Drive, Health and Finances plugins, and partners such as OpenTable, Instacart, DoorDash, Walmart, Best Buy, Figma, HubSpot and Atlassian. The plugin directory has 10,000+ plugins — [Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)
- [vendor] Rules and Auto-review:
  - built-in rules decide when the dot acts alone versus asks;
  - Custom Rules allow, require approval for, or block an action;
  - "Auto-review" checks actions that could affect accounts or share information;
  - "Sensitive tasks, like changing a password, always stay with you" [corrected wording: "Certain sensitive tasks, such as changing a password, always stay with you"];
  - saved passwords can be used without exposing them to the model;
  - monitoring can pause or stop the dot.

  [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Auto-review is a **separate agent**. The dot "can't skip Auto-review or override its decision". Dots "resist attempts to redirect them through emails, documents, or websites", and someone who messages a dot gains no right to direct it. Admins choose apps, read/write scope and which actions need approval — [Dots for Business](https://openai.com/business/dots/)
- [vendor] Custom Instructions:
  - set under Customize → Behavior, or in conversation (e.g. "drafts are fine, but sending requires approval");
  - they do not grant app or computer access and do not override safeguards;
  - "Asking for a draft does not authorize sending it" [corrected wording: the help page says "Asking for a draft doesn't authorize sending it"; it is not on the Introducing dots page].

  [Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)
- [vendor] ChatGPT Wallet (Amex, Chase, Mastercard, Visa): the user approves every purchase and card details stay private. Dots also ask before sending an email or starting a request — [Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)
- [vendor] OpenAI's own caveat: "Dots can still make mistakes, so always review consequential work" — [Introducing dots](https://openai.com/index/introducing-dots/)
- [outsider] Reviews report that OpenAI says prompt-injection risk is "reduced, not eliminated". Not verified on a primary page — [Syntax Dispatch](https://www.syntaxdispatch.com/blog/openai-dots-review)

### Inferences
- The layered gate is the template OpenAI ships at scale: a read-only background phase, user rules, an independent reviewer agent, and hard human-only actions. A small personal app can mirror it cheaply because it has fewer actions.

### Gaps
- I found no published list of which built-in actions are "always ask" beyond email sending, purchases, logins and password changes.
- No audit-log or export of dot actions is described.

## Reception, criticism, failure modes, usage

### Takeaway
Reception is mixed:
- strong distribution and media attention;
- skepticism from practitioners: slow, approval-bound, "reskin of Codex/ChatGPT Work";
- privacy criticism focused on opaque memory, broad data access and unencrypted texting.

No dots-specific usage numbers are published.

### Cited Findings
- [outsider] At the launch live demo, the first dot did not respond ("I guess Dot's having a slow morning"), per Futurism as cited by DEV — [DEV](https://dev.to/max_quimby/openai-shipped-dots-practitioners-shipped-skepticism-23if) → [Futurism](https://futurism.com/artificial-intelligence/openai-agent-fails-live-demo)
- [outsider] A Hacker News launch thread had about 750 points and 629 comments [corrected: the thread itself showed 770 points and 647 comments on 2026-12-09; the 750/629 figures are DEV's snapshot]. One top comment called dots "a dumbed down reskin of Codex/ChatGPT Work"; another said "throughput is limited by my approval" — [HN via DEV](https://news.ycombinator.com/item?id=49896604)
- [outsider] Early testers report tasks taking 20–30 minutes on dots that finish in 5–6 minutes elsewhere. The source is a vendor blog and the model naming is inconsistent — [DEV](https://dev.to/max_quimby/openai-shipped-dots-practitioners-shipped-skepticism-23if)
- [outsider] Privacy expert Paul Walsh says dots give "OpenAI access to massive amounts of personal and professional data" (per a search snippet; the page returned 403) — [Cybernews](https://cybernews.com/ai-news/openai-dots-email-addresses/)
- [outsider] Review verdicts: "AVOID FOR PAID CLIENT WORK on personal Pro plans" ([aidtaskpro](https://aidtaskpro.com/openai-dots-privacy-review-freelancers/)); "worth a controlled pilot … not for unrestricted sensitive data" ([eesel](https://www.eesel.ai/blog/openai-dots-review))
- [vendor] Status incident on 1 Dec 2026: "Degraded performance with Dots and Chat" — [OpenAI Status](https://status.openai.com/incidents/01M8SCPQM8AA90GBT7FDYV7M0Q)
- [vendor] Usage: only company-wide figures exist, no dots numbers. DEV cites The Decoder: ChatGPT has 1.2B weekly users. The dots pages give only testimonials and a customer story (Intentful: research and proposal drafts) — [DEV](https://dev.to/max_quimby/openai-shipped-dots-practitioners-shipped-skepticism-23if); [Intentful story](https://openai.com/business/customer-stories/intentful-dots/)

### Inferences
- The recurring failure modes are:
  - latency;
  - approval fatigue, where the human becomes the bottleneck;
  - opaque, undeletable learned memory;
  - over-broad ingestion of connected data.

  Each one points toward small, reviewable, user-initiated designs.

### Gaps
- No independent measurement of proactive-message usefulness or false-alarm rate.
- No adoption numbers for dots.
- Press dates and plan details often conflict with the primary pages; I used the primary pages wherever the two disagreed.

## OpenAI's stated design principles

### Takeaway
OpenAI frames dots around five ideas:
- "You're always in control";
- acting as an extension of the user ("the way you would do it");
- learning from feedback;
- asking at decision points and before important actions ("on your terms");
- human review of consequential work, with sensitive actions reserved for the user.

Privacy and safety are claimed to be built in "from the ground up". The enforcement is the read-only idle phase plus Auto-review.

### Cited Findings
- [vendor] Stated phrases: "You're always in control"; dots work "the way you would do it"; they improve with feedback; "always review consequential work"; sensitive tasks "always stay with you" — [Introducing dots](https://openai.com/index/introducing-dots/)
- [vendor] Dots act "on your terms", checking in before important actions; privacy, security and safety are built in "from the ground up" — [Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)
- [vendor] Users set goals and control what is handed off. Organizations set access boundaries. Actions are checked independently by Auto-review. The dot takes direction only from its user — [Dots for Business](https://openai.com/business/dots/)
- [outsider] Quoted Pulse-retirement lesson: "Proactive work remains an important part of making ChatGPT more useful"; users value a dedicated place for proactive work — [Digit](https://www.digit.in/news/general/openai-is-retiring-chatgpt-pulse-and-replacing-it-with-scheduled-tasks-here-is-why.html/amp/)

### Inferences
- OpenAI moved from Pulse to dots: away from an unasked daily digest, toward an addressable agent with standing duties and visible activity.
- Most of the principles are about action gating. Few are about memory transparency or interruption etiquette, and that is where outside criticism lands.

### Gaps
- OpenAI has published no principle on interruption, quiet time or notification budgets for dots.
- No published research or eval on proactive timing was found.

## Verification (fact-check pass)

Checked on 2026-12-09 against the cited pages, plus the HN thread and the later parts of the release notes.

1. **Launch 29 Sep 2026; plans; cloud computer; 4,000+ apps; models.** Confirmed. Introducing dots (29 Sep 2026) names Pro and Business Premium, plus an Enterprise beta (with Edu and Healthcare) once an admin enables it. It describes the dot's own cloud computer and browser and "over 4,000 apps", says GPT-6 Astra runs dots, and its 3 Nov 2026 update note adds GPT-6.1 Terra.
2. **2 Dec 2026 expansion.** Confirmed. Bringing dots (2 Dec 2026) covers:
   - Plus worldwide, plus the EEA, UK and Switzerland;
   - "enabled by default on ChatGPT Enterprise";
   - a dots Privacy Center;
   - Wallet, where the user approves every purchase (US only, Plus and Pro);
   - logins from 1Password or ChatGPT's Password Manager;
   - the Activity view.
3. **Two memory layers, deletion only by deleting the dot, disconnecting keeps data.** Confirmed by the help page. The quotes in the body were paraphrases and are now corrected inline to the exact wording.
4. **Read-only proactive research while idle; messages with progress, questions and decisions.** Confirmed by Introducing dots. Its wording is "when you aren't actively working with it" rather than "idle".
5. **No frequency, quiet-hours or snooze setting; the listed controls; Enterprise admins cannot turn off proactive research separately.** Confirmed. The help page documents no frequency, quiet-hours or snooze control. It does document pause, pausing a task in Activity, the Scheduled section, disconnecting apps and turning off texting. The admin sentence is verbatim.
6. **Built-in rules, Custom Rules (allow, require approval, block), a separate Auto-review the dot cannot skip, resistance to redirection, no authority for message senders.** Confirmed. Custom Rules and built-in rules come from Introducing dots; the separate agent, "can't skip it or override its decision", redirection and messaging come from Dots for Business.
7. **Password changes stay with the user; the "mistakes" quote; the "draft" quote.** Corrected. The "mistakes" quote is verbatim. The password line reads "Certain sensitive tasks, such as changing a password, always stay with you". The draft sentence is on the help page, not Introducing dots, and reads "Asking for a draft doesn't authorize sending it".
8. **Channels.** Confirmed, but the cited release notes give only the texting beta (28 Oct) and the email address (8 Dec). Slack, voice and CarPlay come from Bringing dots. Texting in the US, Canada and Mexico via Linq, not end-to-end encrypted, and the lack of mobile-web support come from the help page.
9. **Pulse retired in June 2026, replaced by Scheduled Tasks; no OpenAI primary page.** Corrected. The retirement and the Digit quote are confirmed, but OpenAI's own release notes of 17 Jun 2026 say "Pulse is being sunset as proactive updates move into scheduled tasks", with 14 days of continued Pro access. So a primary page exists. The dots pages themselves still do not mention Pulse.
10. **Practitioner skepticism.** Confirmed. DEV reports the demo stall, the "dumbed down reskin of Codex/ChatGPT Work" comment, "my throughput is limited by my approval", the 20–30 minute tasks and the memory criticism. The HN thread itself now shows 770 points and 647 comments, consistent with "about 750".
11. **Pricing and limits.** Confirmed, with source and wording notes:
    - the first dot being included and dot conversations not counting toward limits come from Introducing dots, not the help page;
    - Codex and Work tasks count;
    - the Plus limit wording is "temporarily raised" and "may go down in the future";
    - the help page confirms no Enterprise fee through 13 Jan 2027, with billing from 14 Jan 2027.
