import CoreML
import Foundation
import SQLite3

/// On-device Russian stress & homograph annotator for TeraTTSv2.
///
/// Mirrors `ruaccent` (`turbo3.1`) without Python or ONNX Runtime:
/// 1. Compact read-only SQLite dictionary (`ruaccent.sqlite`, <1 MB RAM):
///    - `yo_words(word, yo)` for deterministic `ё` restoration
///    - `omographs(word, variants)` for ambiguous stress candidates
///    - `accents(word, pos)` for ~3.19M unambiguous Russian wordforms (packed stress position)
/// 2. Core ML `nn_omograph_int8` (`[1, 128]` Int32, Byte-Level BPE) to disambiguate homographs in context.
/// 3. Core ML `nn_accent` (`[1, 48]` Int32, char-level) as OOV fallback for words not in the dictionary.
///
/// Both neural models load lazily on first homograph / OOV word so startup does not block on
/// compiling/loading `nn_omograph_int8` (86 MB) and parsing its 2.7 MB BPE tables. Call
/// `warmModels()` during one-time install priming (`WimmTera --warm`) to populate the OS ANE cache.
public final class RussianAccentor: @unchecked Sendable {
    public typealias HomographResolver = @Sendable (_ sentence: String, _ variants: [String]) -> String
    public typealias OOVAccentor = @Sendable (_ word: String) -> String

    private let lock = NSLock()
    private var db: OpaquePointer?
    private var accentStmt: OpaquePointer?
    private var omographStmt: OpaquePointer?
    private var yoStmt: OpaquePointer?

    private let omographResolver: HomographResolver?
    private let oovAccentor: OOVAccentor?
    private let warmAction: (@Sendable () throws -> Void)?

    private static let vowels: Set<Character> = Set("аеёиоуыэюяАЕЁИОУЫЭЮЯ")
    private static let tokenRegex = try! NSRegularExpression(
        pattern: #"[A-Za-zА-Яа-яЁё0-9]+|[^A-Za-zА-Яа-яЁё0-9]+"#
    )
    private static let cyrillicWordRegex = try! NSRegularExpression(pattern: #"^[А-Яа-яЁё]+$"#)
    private static let spaceBeforePunctRegex = try! NSRegularExpression(pattern: #"\s+(?=[,.?!:;…])"#)

    /// Opens `ruaccent.sqlite` and optionally wires Core ML homograph & OOV models.
    public init(
        sqliteURL: URL,
        omographResolver: HomographResolver? = nil,
        oovAccentor: OOVAccentor? = nil
    ) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(sqliteURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unable to open sqlite"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "RussianAccentor", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        self.omographResolver = omographResolver
        self.oovAccentor = oovAccentor
        self.warmAction = nil

        try prepareStatement("SELECT pos FROM accents WHERE word = ?1", into: &accentStmt)
        try prepareStatement("SELECT variants FROM omographs WHERE word = ?1", into: &omographStmt)
        try prepareStatement("SELECT yo FROM yo_words WHERE word = ?1", into: &yoStmt)
    }

    private init(
        sqliteURL: URL,
        omographResolver: HomographResolver?,
        oovAccentor: OOVAccentor?,
        warmAction: (@Sendable () throws -> Void)?
    ) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(sqliteURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unable to open sqlite"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "RussianAccentor", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = handle
        self.omographResolver = omographResolver
        self.oovAccentor = oovAccentor
        self.warmAction = warmAction

        try prepareStatement("SELECT pos FROM accents WHERE word = ?1", into: &accentStmt)
        try prepareStatement("SELECT variants FROM omographs WHERE word = ?1", into: &omographStmt)
        try prepareStatement("SELECT yo FROM yo_words WHERE word = ?1", into: &yoStmt)
    }

    /// Opens `ruaccent.sqlite` immediately and wires lazy Core ML runners for homographs and OOV words.
    public convenience init(bundleDirectory: URL, compiledDirectory: URL) throws {
        let sqliteURL = bundleDirectory.appendingPathComponent("ruaccent.sqlite")
        let lazyOmograph = LazyOmographRunner(
            bundleDirectory: bundleDirectory,
            compiledDirectory: compiledDirectory
        )
        let lazyAccent = LazyCharAccentRunner(
            bundleDirectory: bundleDirectory,
            compiledDirectory: compiledDirectory
        )

        try self.init(
            sqliteURL: sqliteURL,
            omographResolver: { sentence, variants in
                lazyOmograph.choose(sentence: sentence, variants: variants)
            },
            oovAccentor: { word in
                lazyAccent.putAccent(word: word)
            },
            warmAction: {
                try lazyOmograph.warm()
                try lazyAccent.warm()
            }
        )
    }

    /// Eagerly compiles/loads the lazy neural accentor models and runs a tiny dummy prediction
    /// on each so macOS's OS ANE cache is populated once (used by `WimmTera --warm`).
    public func warmModels() throws {
        lock.lock()
        defer { lock.unlock() }
        try warmAction?()
    }

    deinit {
        if let accentStmt { sqlite3_finalize(accentStmt) }
        if let omographStmt { sqlite3_finalize(omographStmt) }
        if let yoStmt { sqlite3_finalize(yoStmt) }
        if let db { sqlite3_close(db) }
    }

    private func prepareStatement(_ sql: String, into stmt: inout OpaquePointer?) throws {
        guard let db, sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "prepare failed"
            throw NSError(domain: "RussianAccentor", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    /// Inserts `+` stress markers into Russian words in `text`, preserving existing manual `+` marks.
    public func accent(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        lock.lock()
        defer { lock.unlock() }

        let ns = text as NSString
        let matches = Self.tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var tokens = matches.map { ns.substring(with: $0.range) }
        if tokens.isEmpty { return text }

        // Identify Russian word token indices.
        var wordIndices: [Int] = []
        wordIndices.reserveCapacity(tokens.count / 2 + 1)
        for (i, tok) in tokens.enumerated() {
            let tns = tok as NSString
            if Self.cyrillicWordRegex.firstMatch(in: tok, range: NSRange(location: 0, length: tns.length)) != nil {
                wordIndices.append(i)
            }
        }

        // 1. Deterministic `ё` restoration.
        for idx in wordIndices {
            let original = tokens[idx]
            if let yo = lookupYo(original.lowercased()) {
                tokens[idx] = Self.transferCasing(from: original, to: yo)
            }
        }

        // 2. Context-sensitive homograph resolution.
        if let resolver = omographResolver {
            for idx in wordIndices {
                let current = tokens[idx]
                guard let variants = lookupOmograph(current.lowercased()), variants.count >= 2 else { continue }
                var ctx = tokens
                ctx[idx] = " <w>\(current)</w> "
                let joined = ctx.joined()
                let prepared = Self.spaceBeforePunctRegex.stringByReplacingMatches(
                    in: joined,
                    range: NSRange(location: 0, length: (joined as NSString).length),
                    withTemplate: ""
                )
                let chosen = resolver(prepared, variants)
                tokens[idx] = Self.applyStressedForm(chosen, onto: current)
            }
        }

        // 3. Dictionary stress + OOV neural accentuation.
        for idx in wordIndices {
            let current = tokens[idx]
            if current.contains("+") { continue }
            let lowered = current.lowercased()
            if lowered.contains("ё") { continue }
            let vowelCount = lowered.reduce(0) { $0 + (Self.vowels.contains($1) ? 1 : 0) }
            if vowelCount <= 1 { continue }

            if let packed = lookupAccentPos(lowered) {
                tokens[idx] = Self.insertPackedStress(packed, into: current)
            } else if let oovAccentor {
                tokens[idx] = oovAccentor(current)
            }
        }

        return tokens.joined()
    }

    // MARK: - SQLite lookups (caller holds `lock`)

    private func lookupAccentPos(_ word: String) -> Int? {
        guard let stmt = accentStmt else { return nil }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = word.withCString { sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func lookupOmograph(_ word: String) -> [String]? {
        guard let stmt = omographStmt else { return nil }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = word.withCString { sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else { return nil }
        let raw = String(cString: cStr)
        return raw.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func lookupYo(_ word: String) -> String? {
        guard let stmt = yoStmt else { return nil }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _ = word.withCString { sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: cStr)
    }

    // MARK: - String helpers

    private static func transferCasing(from source: String, to target: String) -> String {
        let sChars = Array(source)
        let tChars = Array(target)
        guard sChars.count == tChars.count else { return target }
        var out = String()
        out.reserveCapacity(target.utf8.count)
        for (a, b) in zip(sChars, tChars) {
            out.append(a.isUppercase ? String(b).uppercased() : String(b).lowercased())
        }
        return out
    }

    private static func applyStressedForm(_ stressed: String, onto original: String) -> String {
        let plain = stressed.replacingOccurrences(of: "+", with: "")
        let origChars = Array(original)
        guard plain.count == origChars.count else { return stressed }
        var out = String()
        out.reserveCapacity(original.utf8.count + 2)
        var origIndex = 0
        for ch in stressed {
            if ch == "+" {
                out.append("+")
            } else {
                out.append(origChars[origIndex])
                origIndex += 1
            }
        }
        return out
    }

    public static func insertPackedStress(_ packed: Int, into word: String) -> String {
        let chars = Array(word)
        let p0 = packed & 0xFF
        let hasSecond = (packed & (1 << 16)) != 0
        let p1 = (packed >> 8) & 0xFF

        var out = String()
        out.reserveCapacity(word.utf8.count + 2)
        for (i, ch) in chars.enumerated() {
            if i == p0 || (hasSecond && i == p1) {
                out.append("+")
            }
            out.append(ch)
        }
        return out
    }
}

// MARK: - Pure-Swift Byte-Level BPE Tokenizer for nn_omograph (turbo3.1)

public final class OmographTokenizer: @unchecked Sendable {
    public static let bosID: Int32 = 0
    public static let padID: Int32 = 1
    public static let eosID: Int32 = 2
    public static let unkID: Int32 = 3

    private let vocab: [String: Int32]
    private let addedTokens: [String: Int32]
    private let mergeRanks: [String: Int]
    private let byteToUnicode: [Character]
    private var bpeCache: [String: [String]] = [:]

    private static let gpt2Regex = try! NSRegularExpression(
        pattern: #"'s|'t|'re|'ve|'m|'ll|'d| ?[^\W\d_]+| ?[0-9]+| ?[^\s\w]+|\s+(?!\S)|\s+"#
    )

    public init(vocabURL: URL, mergesURL: URL, addedTokensURL: URL) throws {
        let vocabData = try Data(contentsOf: vocabURL)
        let rawVocab = try JSONDecoder().decode([String: Int32].self, from: vocabData)
        self.vocab = rawVocab

        let addedData = try Data(contentsOf: addedTokensURL)
        self.addedTokens = try JSONDecoder().decode([String: Int32].self, from: addedData)

        let mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(52_000)
        var rank = 0
        for line in mergesText.split(whereSeparator: \.isNewline) {
            if line.isEmpty || line.hasPrefix("#") { continue }
            if let sp = line.firstIndex(of: " ") {
                let a = line[..<sp]
                let b = line[line.index(after: sp)...]
                ranks["\(a)\u{0}\(b)"] = rank
                rank += 1
            }
        }
        self.mergeRanks = ranks
        self.byteToUnicode = Self.makeByteToUnicodeTable()
    }

    public func encodeText(_ text: String) -> [Int32] {
        if let direct = addedTokens[text] {
            return [direct]
        }
        var ids: [Int32] = []
        // Split around `<w>` and `</w>` markers (added tokens 60256 and 60257).
        for segment in Self.splitWordMarkers(text) {
            if segment.isEmpty { continue }
            if let direct = addedTokens[segment] {
                ids.append(direct)
                continue
            }
            let ns = segment as NSString
            let matches = Self.gpt2Regex.matches(in: segment, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let piece = ns.substring(with: match.range)
                var mapped = String()
                mapped.reserveCapacity(piece.utf8.count * 2)
                for byte in piece.utf8 {
                    mapped.append(byteToUnicode[Int(byte)])
                }
                for subtoken in bpe(mapped) {
                    ids.append(vocab[subtoken] ?? Self.unkID)
                }
            }
        }
        return ids
    }

    /// Encodes `(sentence, variant)` as RoBERTa pair `[0] + a + [2, 2] + b + [2]` padded to `maxLength`.
    public func encodePair(sentence: String, variant: String, maxLength: Int = 128) -> (ids: [Int32], mask: [Int32]) {
        var a = encodeText(sentence)
        let b = encodeText(variant)
        let maxA = max(0, maxLength - b.count - 4)
        if a.count > maxA {
            a = Array(a.prefix(maxA))
        }
        var ids = Array(repeating: Self.padID, count: maxLength)
        var mask = Array(repeating: Int32(0), count: maxLength)

        var cursor = 0
        func emit(_ v: Int32) {
            guard cursor < maxLength else { return }
            ids[cursor] = v
            mask[cursor] = 1
            cursor += 1
        }

        emit(Self.bosID)
        for v in a { emit(v) }
        emit(Self.eosID)
        emit(Self.eosID)
        for v in b { emit(v) }
        emit(Self.eosID)
        return (ids, mask)
    }

    private func bpe(_ token: String) -> [String] {
        if let cached = bpeCache[token] { return cached }
        var word = token.map { String($0) }
        if word.count <= 1 { return word }

        while word.count > 1 {
            var bestRank = Int.max
            var bestFirst = ""
            var bestSecond = ""
            for i in 0..<(word.count - 1) {
                let key = "\(word[i])\u{0}\(word[i + 1])"
                if let r = mergeRanks[key], r < bestRank {
                    bestRank = r
                    bestFirst = word[i]
                    bestSecond = word[i + 1]
                }
            }
            if bestRank == Int.max { break }

            var merged: [String] = []
            merged.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i + 1 < word.count && word[i] == bestFirst && word[i + 1] == bestSecond {
                    merged.append(bestFirst + bestSecond)
                    i += 2
                } else {
                    merged.append(word[i])
                    i += 1
                }
            }
            word = merged
        }
        if bpeCache.count < 8_192 {
            bpeCache[token] = word
        }
        return word
    }

    private static func splitWordMarkers(_ text: String) -> [String] {
        var result: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            let openRange = remaining.range(of: "<w>")
            let closeRange = remaining.range(of: "</w>")
            let nextRange: Range<Substring.Index>?
            switch (openRange, closeRange) {
            case (let o?, let c?):
                nextRange = o.lowerBound < c.lowerBound ? o : c
            case (let o?, nil):
                nextRange = o
            case (nil, let c?):
                nextRange = c
            case (nil, nil):
                nextRange = nil
            }
            guard let range = nextRange else {
                result.append(String(remaining))
                break
            }
            if range.lowerBound > remaining.startIndex {
                result.append(String(remaining[..<range.lowerBound]))
            }
            result.append(String(remaining[range]))
            remaining = remaining[range.upperBound...]
        }
        return result
    }

    private static func makeByteToUnicodeTable() -> [Character] {
        var bs: [Int] = []
        bs.append(contentsOf: 33...126)   // ! .. ~
        bs.append(contentsOf: 161...172)  // ¡ .. ¬
        bs.append(contentsOf: 174...255)  // ® .. ÿ
        var cs = bs
        let present = Set(bs)
        var extra = 0
        for b in 0..<256 where !present.contains(b) {
            bs.append(b)
            cs.append(256 + extra)
            extra += 1
        }
        var table = Array(repeating: Character(" "), count: 256)
        for (b, c) in zip(bs, cs) {
            table[b] = Character(UnicodeScalar(c)!)
        }
        return table
    }
}

// MARK: - Lazy Core ML Model Runners for Homographs & OOV Accents

private final class LazyOmographRunner: @unchecked Sendable {
    private let bundleDirectory: URL
    private let compiledDirectory: URL
    private var runner: CoreMLOmographRunner?
    private var loadFailed = false

    init(bundleDirectory: URL, compiledDirectory: URL) {
        self.bundleDirectory = bundleDirectory
        self.compiledDirectory = compiledDirectory
    }

    func warm() throws {
        let t0 = CFAbsoluteTimeGetCurrent()
        let loaded = try ensureRunner()
        let t1 = CFAbsoluteTimeGetCurrent()
        _ = loaded.choose(sentence: "Я <w>дома</w> .", variants: ["д+ома", "дом+а"])
        let t2 = CFAbsoluteTimeGetCurrent()
        fputs(String(format: "[WimmTera]   nn_omograph: load=%.2fs (model=%.2fs, tok=%.2fs) predict=%.2fs\n",
                     t1 - t0, loaded.modelLoadSeconds, loaded.tokenizerLoadSeconds, t2 - t1), stderr)
    }

    func choose(sentence: String, variants: [String]) -> String {
        guard !variants.isEmpty else { return "" }
        if runner == nil && !loadFailed {
            do {
                runner = try CoreMLOmographRunner(
                    bundleDirectory: bundleDirectory,
                    compiledDirectory: compiledDirectory
                )
            } catch {
                loadFailed = true
            }
        }
        return runner?.choose(sentence: sentence, variants: variants) ?? variants[0]
    }

    private func ensureRunner() throws -> CoreMLOmographRunner {
        if let runner { return runner }
        let loaded = try CoreMLOmographRunner(
            bundleDirectory: bundleDirectory,
            compiledDirectory: compiledDirectory
        )
        self.runner = loaded
        self.loadFailed = false
        return loaded
    }
}

private final class LazyCharAccentRunner: @unchecked Sendable {
    private let bundleDirectory: URL
    private let compiledDirectory: URL
    private var runner: CoreMLCharAccentRunner?
    private var loadFailed = false

    init(bundleDirectory: URL, compiledDirectory: URL) {
        self.bundleDirectory = bundleDirectory
        self.compiledDirectory = compiledDirectory
    }

    func warm() throws {
        let t0 = CFAbsoluteTimeGetCurrent()
        let loaded = try ensureRunner()
        let t1 = CFAbsoluteTimeGetCurrent()
        _ = loaded.putAccent(word: "вайбкодинг")
        let t2 = CFAbsoluteTimeGetCurrent()
        fputs(String(format: "[WimmTera]   nn_accent:   load=%.2fs predict=%.2fs\n", t1 - t0, t2 - t1), stderr)
    }

    func putAccent(word: String) -> String {
        if runner == nil && !loadFailed {
            do {
                runner = try CoreMLCharAccentRunner(
                    bundleDirectory: bundleDirectory,
                    compiledDirectory: compiledDirectory
                )
            } catch {
                loadFailed = true
            }
        }
        return runner?.putAccent(word: word) ?? word
    }

    private func ensureRunner() throws -> CoreMLCharAccentRunner {
        if let runner { return runner }
        let loaded = try CoreMLCharAccentRunner(
            bundleDirectory: bundleDirectory,
            compiledDirectory: compiledDirectory
        )
        self.runner = loaded
        self.loadFailed = false
        return loaded
    }
}

final class CoreMLOmographRunner: @unchecked Sendable {
    private static let seqLen = 128
    private let model: MLModel
    private let tokenizer: OmographTokenizer
    let modelLoadSeconds: Double
    let tokenizerLoadSeconds: Double

    init(bundleDirectory: URL, compiledDirectory: URL) throws {
        let t0 = CFAbsoluteTimeGetCurrent()
        let modelURL = bundleDirectory.appendingPathComponent("nn_omograph_int8.mlpackage")
        // `.cpuOnly` keeps RAM at ~22 MB (vs ~3.1 GB on `.all`/GPU and ~283 MB on ANE),
        // avoids the 4.4–6.4 s MPSGraph Metal compile and ~10 s cold ANE compile,
        // and runs in ~10 ms per homograph.
        self.model = try TeraCoreMLSupport.loadModel(
            packageURL: modelURL,
            compiledCacheDirectory: compiledDirectory,
            computeUnits: .cpuOnly
        )
        let t1 = CFAbsoluteTimeGetCurrent()
        self.tokenizer = try OmographTokenizer(
            vocabURL: bundleDirectory.appendingPathComponent("nn_omograph_vocab.json"),
            mergesURL: bundleDirectory.appendingPathComponent("nn_omograph_merges.txt"),
            addedTokensURL: bundleDirectory.appendingPathComponent("nn_omograph_added.json")
        )
        let t2 = CFAbsoluteTimeGetCurrent()
        self.modelLoadSeconds = t1 - t0
        self.tokenizerLoadSeconds = t2 - t1
    }

    func choose(sentence: String, variants: [String]) -> String {
        guard !variants.isEmpty else { return "" }
        var bestVariant = variants[0]
        var bestScore: Float = -Float.infinity

        for variant in variants {
            let (ids, mask) = tokenizer.encodePair(sentence: sentence, variant: variant, maxLength: Self.seqLen)
            guard let idArr = try? TeraCoreMLSupport.makeInt32Array(shape: [1, Self.seqLen], values: ids),
                  let maskArr = try? TeraCoreMLSupport.makeInt32Array(shape: [1, Self.seqLen], values: mask),
                  let provider = try? MLDictionaryFeatureProvider(dictionary: [
                    "input_ids": MLFeatureValue(multiArray: idArr),
                    "attention_mask": MLFeatureValue(multiArray: maskArr),
                  ]),
                  let output = try? model.prediction(from: provider),
                  let logits = output.featureValue(for: "logits")?.multiArrayValue else {
                continue
            }
            let vals = TeraCoreMLSupport.readFloats(logits, count: 2)
            guard vals.count == 2 else { continue }
            let m = max(vals[0], vals[1])
            let e0 = exp(vals[0] - m)
            let e1 = exp(vals[1] - m)
            let prob1 = e1 / (e0 + e1)
            if prob1 > bestScore {
                bestScore = prob1
                bestVariant = variant
            }
        }
        return bestVariant
    }
}

final class CoreMLCharAccentRunner: @unchecked Sendable {
    private static let seqLen = 48
    private let model: MLModel
    private let vocab: [String: Int32]
    private let id2label: [Int: String]
    private let bosID: Int32
    private let eosID: Int32
    private let unkID: Int32

    init(bundleDirectory: URL, compiledDirectory: URL) throws {
        let modelURL = bundleDirectory.appendingPathComponent("nn_accent.mlpackage")
        // nn_accent is a tiny 2.1 MB FP32 model (seqLen=48); CPU avoids pointless FP32 ANE compile.
        self.model = try TeraCoreMLSupport.loadModel(
            packageURL: modelURL,
            compiledCacheDirectory: compiledDirectory,
            computeUnits: .cpuOnly
        )
        let vocabText = try String(contentsOf: bundleDirectory.appendingPathComponent("nn_accent_vocab.txt"), encoding: .utf8)
        var v: [String: Int32] = [:]
        for (i, line) in vocabText.components(separatedBy: .newlines).enumerated() {
            if !line.isEmpty { v[line] = Int32(i) }
        }
        self.vocab = v
        self.bosID = v["[bos]"] ?? 2
        self.eosID = v["[eos]"] ?? 3
        self.unkID = v["[unk]"] ?? 1

        let cfgData = try Data(contentsOf: bundleDirectory.appendingPathComponent("nn_accent_config.json"))
        let cfg = try JSONSerialization.jsonObject(with: cfgData) as? [String: Any]
        let rawMap = cfg?["id2label"] as? [String: String] ?? [:]
        var map: [Int: String] = [:]
        for (k, val) in rawMap {
            if let ik = Int(k) { map[ik] = val }
        }
        self.id2label = map
    }

    func putAccent(word: String) -> String {
        let chars = Array(word)
        let lowerChars = Array(word.lowercased())
        let maxChars = Self.seqLen - 2
        let count = min(lowerChars.count, maxChars)
        guard count > 0 else { return word }

        var ids = Array(repeating: Int32(0), count: Self.seqLen)
        var mask = Array(repeating: Int32(0), count: Self.seqLen)
        let types = Array(repeating: Int32(0), count: Self.seqLen)

        ids[0] = bosID
        mask[0] = 1
        for i in 0..<count {
            ids[i + 1] = vocab[String(lowerChars[i])] ?? unkID
            mask[i + 1] = 1
        }
        ids[count + 1] = eosID
        mask[count + 1] = 1

        guard let idArr = try? TeraCoreMLSupport.makeInt32Array(shape: [1, Self.seqLen], values: ids),
              let maskArr = try? TeraCoreMLSupport.makeInt32Array(shape: [1, Self.seqLen], values: mask),
              let typeArr = try? TeraCoreMLSupport.makeInt32Array(shape: [1, Self.seqLen], values: types),
              let provider = try? MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: idArr),
                "attention_mask": MLFeatureValue(multiArray: maskArr),
                "token_type_ids": MLFeatureValue(multiArray: typeArr),
              ]),
              let output = try? model.prediction(from: provider),
              let logits = output.featureValue(for: "logits")?.multiArrayValue else {
            return word
        }

        let numLabels = max(1, id2label.count)
        let all = TeraCoreMLSupport.readFloats(logits, count: Self.seqLen * numLabels)
        guard all.count >= (count + 1) * numLabels else { return word }

        var out = String()
        out.reserveCapacity(word.utf8.count + 2)
        for i in 0..<chars.count {
            if i < count {
                let base = (i + 1) * numLabels
                var maxVal = -Float.infinity
                var bestIdx = 0
                for l in 0..<numLabels {
                    let val = all[base + l]
                    if val > maxVal {
                        maxVal = val
                        bestIdx = l
                    }
                }
                var sumExp: Float = 0
                for l in 0..<numLabels {
                    sumExp += exp(all[base + l] - maxVal)
                }
                let prob = 1.0 / sumExp
                let label = id2label[bestIdx] ?? "NO"
                if label != "NO" && label != "STRESS_SECONDARY" && prob >= 0.55 {
                    out.append("+")
                }
            }
            out.append(chars[i])
        }
        return out
    }
}

// MARK: - Lightweight Russian Number Expansion

public enum RussianNumberExpander {
    private static let numberRegex = try! NSRegularExpression(
        pattern: #"(?<![A-Za-zА-Яа-яЁё.])[-−]?\d+(?:[.,]\d+)?(?![A-Za-zА-Яа-яЁё.])"#
    )

    public static func expand(in text: String) -> String {
        let ns = text as NSString
        let matches = numberRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }

        var result = ""
        result.reserveCapacity(text.utf8.count + matches.count * 16)
        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                result.append(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            let raw = ns.substring(with: match.range)
            result.append(spellOut(raw))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            result.append(ns.substring(from: cursor))
        }
        return result
    }

    public static func spellOut(_ literal: String) -> String {
        var s = literal.replacingOccurrences(of: "−", with: "-")
        var prefix = ""
        if s.hasPrefix("-") {
            prefix = "минус "
            s.removeFirst()
        }
        if let sepIdx = s.firstIndex(where: { $0 == "." || $0 == "," }) {
            let intPart = String(s[..<sepIdx])
            let fracPart = String(s[s.index(after: sepIdx)...])
            if let iv = Int64(intPart), let fv = Int64(fracPart), fracPart.count <= 3 {
                let intWords = cardinal(iv, feminine: true)
                let intUnit = (iv % 10 == 1 && iv % 100 != 11) ? "целая" : "целых"
                let fracWords = cardinal(fv, feminine: true)
                let unitForms: (String, String) = switch fracPart.count {
                case 1: ("десятая", "десятых")
                case 2: ("сотая", "сотых")
                default: ("тысячная", "тысячных")
                }
                let fracUnit = (fv % 10 == 1 && fv % 100 != 11) ? unitForms.0 : unitForms.1
                return prefix + "\(intWords) \(intUnit) \(fracWords) \(fracUnit)"
            }
        }
        if let value = Int64(s) {
            return prefix + cardinal(value, feminine: false)
        }
        return literal
    }

    public static func cardinal(_ n: Int64, feminine: Bool = false) -> String {
        if n == 0 { return "ноль" }
        if n < 0 { return "минус " + cardinal(-n, feminine: feminine) }
        if n >= 1_000_000_000 { return String(n) }

        var parts: [String] = []
        let millions = Int(n / 1_000_000)
        let thousands = Int((n / 1_000) % 1_000)
        let remainder = Int(n % 1_000)

        if millions > 0 {
            parts.append(under1000(millions, feminine: false))
            parts.append(plural(millions, one: "миллион", few: "миллиона", many: "миллионов"))
        }
        if thousands > 0 {
            parts.append(under1000(thousands, feminine: true))
            parts.append(plural(thousands, one: "тысяча", few: "тысячи", many: "тысяч"))
        }
        if remainder > 0 {
            parts.append(under1000(remainder, feminine: feminine))
        }
        return parts.joined(separator: " ")
    }

    private static func under1000(_ n: Int, feminine: Bool) -> String {
        let hundreds = ["", "сто", "двести", "триста", "четыреста", "пятьсот", "шестьсот", "семьсот", "восемьсот", "девятьсот"]
        let tens = ["", "", "двадцать", "тридцать", "сорок", "пятьдесят", "шестьдесят", "семьдесят", "восемьдесят", "девяносто"]
        let teens = ["десять", "одиннадцать", "двенадцать", "тринадцать", "четырнадцать", "пятнадцать", "шестнадцать", "семнадцать", "восемнадцать", "девятнадцать"]
        let onesMasc = ["", "один", "два", "три", "четыре", "пять", "шесть", "семь", "восемь", "девять"]
        let onesFem = ["", "одна", "две", "три", "четыре", "пять", "шесть", "семь", "восемь", "девять"]

        var out: [String] = []
        let h = n / 100
        let r = n % 100
        if h > 0 { out.append(hundreds[h]) }
        if r >= 10 && r < 20 {
            out.append(teens[r - 10])
        } else {
            let t = r / 10
            let o = r % 10
            if t > 0 { out.append(tens[t]) }
            if o > 0 { out.append((feminine ? onesFem : onesMasc)[o]) }
        }
        return out.joined(separator: " ")
    }

    private static func plural(_ n: Int, one: String, few: String, many: String) -> String {
        let mod100 = n % 100
        if mod100 >= 11 && mod100 <= 19 { return many }
        switch n % 10 {
        case 1: return one
        case 2, 3, 4: return few
        default: return many
        }
    }
}
