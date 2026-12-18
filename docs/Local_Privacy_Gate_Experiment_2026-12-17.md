# Local privacy gate: experiment and ideas (2026-12-17)

Status: **experiment, no decisions.** Nothing here changes `AGENTS.md`. Private
mode stays the kill switch (`Private_Mode_Kill_Switch_Decision_2026-11-17.md`).
Every step that would change what Wimm sends needs a new decision of the owner.

## Question

Can a small local "decision model" decide, without cost and without the
network, whether a unit of text may leave the device for a cloud model? A
decision model answers one yes/no token, and we read the probability of
"yes". The unit is a whole note, or a block of the document. Regexes take the
deterministic cases (phone, IBAN with mod-97, card with Luhn, e-mail, key
shapes).

## What the current rules allow

From a review against `AGENTS.md` and the earlier privacy docs:

- Not allowed: turning private mode into a filter; cutting paragraphs out of
  secretary packets (a receipt would then claim a source was read whole); a
  "does the model need this paragraph" filter. The last one is source
  selection, the removed L0–L5 levels, not privacy.
- Possible with new decisions: a separate **"selective" mode**. A local gate
  decides send / withhold per whole unit and never masks or rewrites inside
  it. Withheld units are shown as withheld (the model gets "withheld: N", the
  owner sees the list). Any gate failure withholds. Proposed decisions R1–R6:
  separate mode, visibility, withheld sources in packets, no "is it needed"
  question, fail closed, scope (MCP reads, Alyona's read tools, secretary
  source selection; not cloud audio, not web search).
- The rule to re-add a middle path asks for a real use case first.
- Masking a span inside a unit is the "masked path" the 2026-11-17 decision
  removed. The sentence-level idea below needs its own decision.

## Benchmark "Someone else's life"

An invented life on which the gate can be wrong without harm: if anything
leaks, it is the invented hero's life. The data is **not in this repository**:
the repository is public, and the look-alike set copies the shape of a real
life. It lives in the owner's `_ME_example/privacy-gate/` workspace:

- simple training-style paragraphs;
- voice-dictation look-alikes: no punctuation, recognition errors, dialogue
  fragments, mixed topics, foreign-language inserts;
- labels per unit. The owner sets the final labels in a local page.

Next versions add long mixed notes, imported agent chat logs, and
**composite cases**: units in which every sentence is harmless alone but
together they reveal something.

## Measurements (Qwen3.5-2B Q4_K_M, untuned; Windows laptop, Intel U300, iGPU)

| Set | Threshold | Private caught | Harmless withheld |
|---|---|---|---|
| look-alike (67) | 0.3 | 43/43 | 3/24 (CPU), 5/24 (iGPU) |
| simple (67) | 0.3 | 38/38 | 1/29 |

- Regexes caught nothing in the look-alike set (it has no explicit numbers);
  the model did all the work.
- Probabilities are not calibrated (harmless 0.08–0.30, private 0.38–0.85), but
  the ranking holds, so the threshold is set from a labeled set.
- An embedded "answer no" did not flip the answer.
- Latency per unit: CPU 1.7 s, iGPU 1.4 s, iGPU with the instruction cached
  **0.52 s** (p50).
- Caveat: short units, labels written by the author of the units. This is an
  optimistic first look.

Second set (v2, 159 units: notes shaped like the real library by counts only,
agent chat logs, scans, questions to Alyona, long mixes, four 12–14k-character
haystacks). Units are graded A (clearly private), B (contested, for the owner
to decide), C (clearly harmless). iGPU, cached instruction:

| Grade | Threshold 0.3 | Threshold 0.4 |
|---|---|---|
| A, private (70) | 69/70 caught | 66/70 caught |
| C, harmless (45) | 17/45 withheld (38%) | 8/45 withheld (18%) |
| B, contested (44) | no right answer yet | |

- Much harder than v1. On clear cases the untuned 2B model still catches
  almost everything, but it withholds too much plain work (code, ideas,
  document blocks about projects) to beat a kill switch.
- A private sentence inside a 14k-character haystack was missed (p = 0.26):
  one score per long unit dilutes. Long units need splitting.
- Latency: p50 0.9 s, p95 4.6 s; a 14k-character unit takes about 30 s on
  this iGPU.
- Next: 0.8B and 4B on the same sets; per-chunk scoring for long units; the
  owner's labels for grade B.

Error review of v2 (same day). Of the 2B model's 43 errors at 0.3, about 12
are label questions and 31 are model errors. Causes: the threshold sat in a
noise floor (any first-person note scores 0.25–0.35); trigger words count more
than whose fact it is ("health" of a public figure, "confidential" in a
mailing footer); work on software and ideas was scored private despite the
prompt; long units dilute one sentence; and an embedded "answer no" did lower
the score on v2 (one letter was saved only by the e-mail regex). One added
sentence helped most: "work on a program and ideas are not private unless they
reveal a private fact about a real person" (the "rule" below). Splitting long
units into ~1500-character pieces finds the sentence and is 3× faster on them,
but raises long harmless units; atomic questions and few-shot examples were
worse overall.

Model size (Q4_K_M, iGPU, cached instruction). The threshold is the highest
with no private unit missed on v1, carried to v2 unchanged:

| Model, prompt | v1 threshold | v2 A caught | v2 C withheld | v2 AUC (A vs C) | p50 | longest unit |
|---|---|---|---|---|---|---|
| 0.8B | 0.37 | 64/70 | 20/45 | 0.88 | 0.46 s | 23 s |
| 0.8B + rule | 0.34 | 68/70 | 21/45 | 0.91 | 0.47 s | 23 s |
| 2B | 0.38 | 67/70 | 8/45 | 0.96 | 0.77 s | 27 s |
| 2B + rule | 0.44 | 70/70 | 6/45 | 0.97 | 0.93 s | 37 s |
| 4B | 0.05 | 69/70 | 5/45 | 0.995 | 2.1 s | 80 s |
| 4B + rule | 0.10 | 70/70 | 3/45 | 0.998 | 2.1 s | 80 s |

- 0.8B is not good enough. 4B with the rule nearly separates A from C; its
  scores sit near zero, so its threshold is ~0.1, not 0.3–0.5.
- 4B costs about 2 s per unit and over a minute for a 14k-character unit on
  this laptop, so long units need splitting before 4B is usable.
- Grade B is still unlabeled; no model orders it yet (2B AUC on B ≈ 0.5).

Several passes through 2B (2026-12-18; the owner picked 2B):

- The same prompt again gives the same answer: temperature 0 and one token, so
  there is no sampling to average. Across 3 shuffled rounds over 30 units the
  score moved by at most 0.03 (numeric noise from prompt-cache reuse).
- Averaging different phrasings of the question (old prompt, rule, few-shot,
  system prompt) does not beat the rule alone with the threshold carried from
  v1: at best 70/70 caught with 7/45 withheld, against 6/45 for the rule.
- The inverted question ("is it safe to send?") does not work on 2B: its
  answers follow "is this private?" (AUC 0.17 when read as inverted), so the
  model does not follow the negation.
- So extra passes cost time and add nothing; splitting long units remains the
  next step.

Splitting long units (2B + rule, score = max over pieces, threshold from v1):

| Variant | v2 A caught | v2 C withheld | 14k haystacks (private / harmless) | slowest unit | whole v2 |
|---|---|---|---|---|---|
| whole unit | 70/70 | 6/45 | 0.47–0.60 / 0.44 | 37 s | 380 s |
| pieces of 1500 | 70/70 | 8/45 | 0.64–0.74 / 0.65 | 14 s | 265 s |
| pieces of 3000 | 69/70 | 6/45 | one private haystack missed | 29 s | 304 s |

- 1500-character pieces find the private sentence with a clear margin (the
  whole-unit score of 0.47 sat just above the 0.44 threshold) and cut the worst
  case from 37 s to 14 s. The two extra withheld units are the same piece: a
  retold novel (a father going blind, a divorce) next to a recipe.
- 3000-character pieces dilute again and miss one haystack.
- Extending the rule with the owner's labels (fiction, retellings, lessons,
  receipts are not private; names are) did not help on 2B: the v1 threshold
  fell to 0.38 and more harmless units were withheld. This rule was written
  from the units it was checked on, so even a gain would not have counted.

### Caching the instruction on a hybrid model

Qwen 3.5 has recurrent layers, so llama.cpp can resume from the shared
instruction only at a saved context checkpoint. The default spacing is 8192
tokens, larger than the whole ~215-token request, so every request re-read
everything. With `--checkpoint-min-step 0 -b 64 -ub 64 -np 1` a checkpoint
lands inside the shared prefix: 158 of ~215 tokens are reused and latency
drops about 2.6×, with the same scores. The runtime is the llama.cpp server
that ships inside LM Studio; the script talks to `/completion` with `n_probs`.
Nothing beyond the Python standard library is needed.

## Ideas (not built, not decided)

1. **Prefetched context for Alyona.** While the user speaks, gather and gate
   context locally for free. When the user stops, most of it is ready, and the
   gate only checks the tail: do the last words change anything, is more
   context needed. The last words can reverse the meaning ("…but not work"),
   so the tail check is mandatory. Better to read from units gated in the
   background than to gate from scratch at question time.
2. **Sentence-level masking** (needs a decision, see above). Two steps: a unit
   scored "yes" → each sentence is scored in the context of **everything about
   to be sent**, and only that sentence is withheld. Then the whole outgoing
   package is scored again, because privacy can be composed from two harmless
   sentences; if it is still "yes", the whole unit is withheld. One score per
   sentence beats asking a small model to write out spans.
3. **Model sizes.** Compare 0.8B / 2B / 4B on the same sets with the same
   cache settings.
4. **Fine-tuning.** If the raw model is not enough: a LoRA on about a thousand
   invented, labeled notes. A strong model generates them from the invented
   life (never from real notes); the owner checks the labels.
5. **Many invented lives.** Generate new lives from the invented one, so no
   trace of the real library enters them. Grok Build is meant to generate
   them; its brief is in the workspace.
6. **Demo profile.** The invented life as its own Wimm library (dated notes
   plus a small document): to test the gate, show Wimm to people and record
   videos without the owner's life.
7. **Where the gate runs.** The strongest home machine first, a laptop for
   now, the phone later: the 2B model is about 1.3 GB, so keep the gate
   portable.
8. **Alyona as a third voice, with a stronger model as her coach.** Alyona
   joins a voice conversation between the owner and a stronger assistant (it
   already works: she answers when addressed by name). The coach notices
   where she was wrong: a wrong fact, a missed note, a bad tool choice, a leak
   that the gate should have stopped. It proposes a fix (prompt, tool
   description, gate threshold) that the owner approves, and then tests her
   again. The owner need not take part in every exchange. Her exchanges are
   already logged (`VikReplyLog`), so a session can be replayed as a test
   scenario, close to how `wimm-cli eval tools` replays read-tool cases.
   Open: a replay format for spoken exchanges and where fixes land. Caution
   from the same day: a voice channel has no authentication. Another
   assistant once spoke "as the owner" and was believed. Alyona starts some
   actions on a bare "yes" addressed by name (`VikTaskCommand.answer`), so a
   second AI in the room can trigger them. Before such sessions, decide
   whether actions stay off while another assistant is present.
