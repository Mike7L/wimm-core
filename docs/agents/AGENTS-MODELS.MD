# Model requests and cost

Apply the [private-mode rules](../../AGENTS.md) to all providers.

## Алёна and search

- `ModelSelection.vikModel` selects `GeminiChatStream` or `ClaudeChatStream`.
  Keep prompt, read budget, tools and search policy equivalent. Use Anthropic
  Messages with the owner's `AnthropicKey`, never a Claude Code subscription.
  CLI key lookup checks app defaults before Keychain.
- Declare Google Search grounding (`GeminiChatStream.WebSearch`, billed per
  query) or Anthropic `web_search` in the same request. Never send text read
  from notes or the document in queries. The prompt permits only general
  questions in the model's own words.
- Save queries in `### web_search` in the reply log. `VikSearchAudit` detects
  overlap with reads **after** transmission. It cannot prevent leaks.
  Studio logs counts only (`[Vik] web_search_audit`). Inspect via
  `wimm-cli eval search-leaks`.

## Request construction

- Open every connection to a provider with `LLMTransport.send` or `.stream`:
  they ask private mode last, right before it, and a cancelled task cancels its
  request. `scripts/tests/test_model_requests.py` fails on any other sender.
  When a request has several forms or a fallback, pass
  `PrivateMode.isRefusal` errors on instead of trying the next one.
- What a chat says to a model is decided in `Rust/crates/wimm-core/src/model.rs`
  and `model/`: bodies, reading the reply, history, repeats, limits, usage.
  `ModelExchange.swift` owns the connection, key, clock, cancellation, tools and
  event log. After a change run `cargo test --test model_parity` and
  `RustModelParityTests`; change `swift_model.json` only for an intended
  difference and list it in `model_parity.rs`.
- Use `ModelSampling`. Omit `temperature`, `topP` and `topK` for Gemini 3.x
  even through OpenRouter. Preserve earlier models' settings. Keep explicit
  thinking levels across tool continuations. Avoid `minimal` on Gemini 3.8.
- `ClaudeChatStream` omits sampling fields. Keep `system` and `tools` stable
  across rounds, with no clock or IDs. Put `cache_control` on the system
  block and at request level only. Append history without modifying,
  dropping or reordering blocks, including signed thinking and search results.
- Keep `tokens_*` log keys and include counters in `usageCounterKeys` for
  redaction. Prompt totals include `audio` and `cached`. Add `tokens_thoughts`
  separately. `ModelPricing.tableURL` reads library `config/model_prices.json`
  (seed via `wimm-cli cost --init-prices`).
- Keep glossary `2026-07-28.ab-v3` as spelling evidence for NoteCard
  extraction. Stamp only model-generated cards. The secretary cannot edit
  the glossary. Do not rely on Apple Foundation Models for Russian.
