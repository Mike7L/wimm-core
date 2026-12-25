import Foundation
import WimmDomain

/// Handles NoteCard read/write and metadata operations.
public actor MetadataRepository: @preconcurrency MetadataRepositoryProtocol {
    public struct TranscriptionInfo: Sendable {
        public let provider: String?
        public let model: String?
        public let hasRaw: Bool
        public let speechStatus: TranscriptionSpeechStatus?

        public init(
            provider: String?,
            model: String?,
            hasRaw: Bool,
            speechStatus: TranscriptionSpeechStatus? = nil
        ) {
            self.provider = provider
            self.model = model
            self.hasRaw = hasRaw
            self.speechStatus = speechStatus
        }
    }

    // MARK: - In-memory metadata cache (avoids re-reading .meta.json within the same batch)
    private struct CachedMeta {
        let rawData: Data
        let dict: [String: Any]
    }
    private var metaCache: [String: CachedMeta] = [:]
    private var metaCacheTimestamp: Date?
    private let metaCacheTTL: TimeInterval = 2.0

    /// Successful physical sidecar reads, including legacy fallbacks. Useful
    /// for verifying that journal updates do not decode unchanged entries.
    public private(set) var sidecarReadCount = 0

    public init() {}

    private func readSidecar(at url: URL) -> Data? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        sidecarReadCount += 1
        return data
    }

    /// Ensure raw Data + parsed dict are cached for this file. Returns the cache entry.
    @discardableResult
    private func ensureCached(for file: URL) -> CachedMeta? {
        let key = file.lastPathComponent
        // Check TTL: if cache is older than TTL, wipe everything
        if let ts = metaCacheTimestamp, Date().timeIntervalSince(ts) > metaCacheTTL {
            metaCache.removeAll(keepingCapacity: true)
            metaCacheTimestamp = nil
        }
        if let cached = metaCache[key] {
            return cached
        }
        let metaURL = FileStore.metadataURL(forRecordingURL: file)
        guard let data = readSidecar(at: metaURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        let entry = CachedMeta(rawData: data, dict: obj)
        metaCache[key] = entry
        if metaCacheTimestamp == nil { metaCacheTimestamp = Date() }
        return entry
    }

    /// Returns parsed dict from cache (convenience for dict-based consumers).
    private func cachedMeta(for file: URL) -> [String: Any] {
        return ensureCached(for: file)?.dict ?? [:]
    }

    /// Returns raw Data from cache (for direct Codable decode without double-parse).
    private func cachedRawData(for file: URL) -> Data? {
        return ensureCached(for: file)?.rawData
    }

    /// Invalidate cache for a specific file (call after writes)
    private func invalidateMetaCache(for file: URL) {
        metaCache.removeValue(forKey: file.lastPathComponent)
    }

    /// Minimal Codable wrapper — decodes only noteCard from raw .meta.json Data in one pass
    private struct MetaNoteCardWrapper: Decodable {
        let noteCard: NoteCard?
    }

    // MARK: - NoteCards

    /// One disk read and one JSON parse. The note card is decoded from its
    /// own object, not by parsing the whole sidecar a second time.
    public func metadataForBuild(
        for file: URL,
        includeSearchText: Bool
    ) -> sending (dictionary: [String: Any], noteCard: NoteCard?, searchText: String) {
        let metaURL = FileStore.metadataURL(forRecordingURL: file)
        guard let data = readSidecar(at: metaURL),
              let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return ([:], nil, "") }
        let card = Self.noteCard(in: dictionary)
        let searchText = includeSearchText
            ? NoteBuilder.searchableMetadataText(bytes: data, parsed: dictionary)
            : ""
        return (dictionary, card, searchText)
    }

    public func metadataAndNoteCard(for file: URL) -> sending ([String: Any], NoteCard?) {
        let built = metadataForBuild(for: file, includeSearchText: false)
        return (built.dictionary, built.noteCard)
    }

    /// Decode only the card object. Journal construction no longer runs a
    /// second parser over transcripts and attachment text.
    static func noteCard(in metadata: [String: Any]) -> NoteCard? {
        guard let object = metadata["noteCard"], !(object is NSNull),
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object)
        else { return nil }
        return try? JSONDecoder().decode(NoteCard.self, from: data)
    }

    public func existingNoteCard(for file: URL) -> NoteCard? {
        // Direct Codable decode from raw Data — no dict→re-serialize round trip
        guard let data = cachedRawData(for: file) else { return nil }
        do {
            return try JSONDecoder().decode(MetaNoteCardWrapper.self, from: data).noteCard
        } catch {
            log("existingNoteCard: Decoding failed for \(file.lastPathComponent): \(error)")
            return nil
        }
    }

    public func naiveNoteCard(for file: URL, transcript: String) -> NoteCard? {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let title =
            trimmed.split(separator: ".").first.map { String($0.prefix(64)) }
            ?? String(trimmed.prefix(64))
        let summary = trimmed.count > 160 ? String(trimmed.prefix(160)) + "…" : trimmed
        return NoteCard(
            note_file: file.lastPathComponent, lang: nil, title: title, summary: summary)
    }

    /// Writes a model's card. What the user made of the card before stays: flags, edited text, links.
    /// `isFallback`: only for a note that has no card.
    @discardableResult
    public func upsertNoteCard(for file: URL, card: NoteCard, glossary: [String: String]? = nil,
                               isFallback: Bool = false) throws -> NoteChange.Outcome {
        defer { invalidateMetaCache(for: file) }
        let lang = (card.lang as Any?) ?? NSNull()
        return try NoteChange.make("card", [
            "card": [
                "schema": card.schema,
                "note_file": card.note_file,
                "lang": lang,
                "title": card.title,
                "summary": card.summary,
                "refined_text": (card.refined_text as Any?) ?? NSNull(),
                "refined_edited_at": card.refined_edited_at?.timeIntervalSinceReferenceDate ?? NSNull(),
                "agent_recommendation": (card.agent_recommendation as Any?) ?? NSNull(),
                "agent_reason": (card.agent_reason as Any?) ?? NSNull(),
                "is_artifact": card.is_artifact,
                "is_liked": card.is_liked,
                "is_insight": card.is_insight,
                "processed_at": card.processed_at?.timeIntervalSinceReferenceDate ?? NSNull(),
                "connected_note_ids": (card.connected_note_ids as Any?) ?? NSNull(),
            ] as [String: Any],
            "lang": lang, "glossary": (glossary as Any?) ?? NSNull(), "is_fallback": isFallback,
        ], of: file)
    }

    /// The note is to be analyzed again: its card counts as unfinished until then.
    @discardableResult
    public func reopenNoteCard(for file: URL) throws -> NoteChange.Outcome {
        defer { invalidateMetaCache(for: file) }
        return try NoteChange.make("card_again", of: file)
    }

    // MARK: - Metadata

    public func metadata(for file: URL) -> sending [String: Any] {
        // Read fresh from disk to satisfy Swift 6 'sending' — result is in a disconnected region
        let metaURL = FileStore.metadataURL(forRecordingURL: file)
        guard let data = readSidecar(at: metaURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return obj
    }

    public func transcriptionInfo(for file: URL) -> TranscriptionInfo {
        // Old notes may keep it only in the sidecar of their `_mini` copy (not cached — rare path).
        let mini = FileStore.metadataURL(forRecordingURL: FileStore.miniURL(forRecordingURL: file))
        let transcription = cachedMeta(for: file)["transcription"] as? [String: Any]
            ?? readSidecar(at: mini).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["transcription"]
            as? [String: Any]
        return Self.transcriptionInfo(from: transcription ?? [:])
    }

    /// The same of a dictionary already read. A model or provider that is not there is
    /// told from the raw answer or the model's name.
    nonisolated public static func transcriptionInfo(from transcription: [String: Any]) -> TranscriptionInfo {
        func value(_ key: String) -> String? {
            guard let text = (transcription[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return text
        }
        let provider = value("provider")
        let model = value("model")
        let raw = value("raw")
        // Complete metadata needs no parsing of a potentially large raw
        // provider response. Missing raw alone never triggers inference.
        let inferred = provider == nil || model == nil
            ? inferProviderAndModel(existingModel: model, raw: raw)
            : (provider: nil as String?, model: nil as String?)
        return TranscriptionInfo(
            provider: provider ?? inferred.provider,
            model: model ?? inferred.model,
            hasRaw: raw != nil,
            speechStatus: value("speechStatus").flatMap(TranscriptionSpeechStatus.init(rawValue:))
        )
    }

    // MARK: - Private helpers

    nonisolated private static func inferProviderAndModel(existingModel: String?, raw: String?) -> (
        provider: String?, model: String?
    ) {
        var provider: String?
        var model = existingModel

        if let raw, !raw.isEmpty,
            let data = raw.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            if model == nil,
                let candidate = (dict["model"] as? String)?.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                !candidate.isEmpty
            {
                model = candidate
            }
            if provider == nil {
                let p = (dict["provider"] as? String) ?? (dict["vendor"] as? String)
                let trimmed = p?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let trimmed, !trimmed.isEmpty { provider = trimmed }
            }
        }

        if let raw, !raw.isEmpty {
            if model == nil, let value = capture("\"model\"", in: raw) { model = value }
            if provider == nil, let value = capture("\"provider\"", in: raw) { provider = value }
        }

        if let model, provider == nil {
            let lower = model.lowercased()
            if lower.hasPrefix("gpt-") {
                provider = "openai"
            } else if lower.hasPrefix("gemini-") || lower.hasPrefix("models/") {
                provider = LLMCfg.Provider.gemini.rawValue
            } else if model.contains("/") {
                provider = String(model.split(separator: "/").first ?? "")
            }
        }

        return (provider, model)
    }

    nonisolated private static func capture(_ key: String, in string: String) -> String? {
        let pattern = "\\\(key)\\s*:\\s*\"([^\"]+)\""
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsString = string as NSString
        let range = NSRange(location: 0, length: nsString.length)
        guard let match = regex.firstMatch(in: string, range: range), match.numberOfRanges > 1
        else { return nil }
        let captureRange = match.range(at: 1)
        guard captureRange.location != NSNotFound else { return nil }
        return nsString.substring(with: captureRange)
    }
}
