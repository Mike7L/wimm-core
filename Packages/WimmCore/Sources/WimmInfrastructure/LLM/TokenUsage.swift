import Foundation

/// Token counters as reported by the provider for a single call.
///
/// Every field is optional on purpose: a missing counter means "the provider
/// did not say", which is different from zero. Cost estimation skips unknown
/// fields rather than treating them as free.
///
/// `audioTokens` / `cachedInputTokens` are carved out of `inputTokens` by both
/// providers (Gemini reports them inside `promptTokensDetails`), so they are
/// *breakdowns*, not additional charges — summing them into the input count
/// would double-bill the audio, which is the single most expensive modality
/// here.
///
/// `thoughtsTokens` is the opposite: Gemini reports its hidden reasoning
/// (`thoughtsTokenCount`) *outside* `candidatesTokenCount` and bills it at the
/// output rate, so it is an addition to the output, not a part of it.
struct TokenUsage {
    var inputTokens: Int?
    var outputTokens: Int?
    var totalTokens: Int?
    var cachedInputTokens: Int?
    var audioTokens: Int?
    var thoughtsTokens: Int?

    var isEmpty: Bool {
        inputTokens == nil && outputTokens == nil && totalTokens == nil
            && cachedInputTokens == nil && audioTokens == nil && thoughtsTokens == nil
    }

    /// Flattened into the `attributes` bag of the unified event log. Keys are
    /// stable — `wimm-cli cost` reads them back (`costs.rs` in the core), so
    /// renaming one silently drops history.
    var logAttributes: [String: String] {
        var attrs: [String: String] = [:]
        if let inputTokens { attrs["tokens_in"] = String(inputTokens) }
        if let outputTokens { attrs["tokens_out"] = String(outputTokens) }
        if let totalTokens { attrs["tokens_total"] = String(totalTokens) }
        if let cachedInputTokens { attrs["tokens_cached_in"] = String(cachedInputTokens) }
        if let audioTokens { attrs["tokens_audio"] = String(audioTokens) }
        if let thoughtsTokens { attrs["tokens_thoughts"] = String(thoughtsTokens) }
        return attrs
    }
}

/// Names for the kind of work an LLM call was doing, logged as the `operation`
/// attribute. Cost reporting groups by this, so the vocabulary has to stay
/// small and stable.
public enum LLMOperation: String, Sendable {
    case transcribe
    case ocr
    case agent
    /// Live spoken conversation in Studio (the angel-and-demon window).
    case conversation
}
