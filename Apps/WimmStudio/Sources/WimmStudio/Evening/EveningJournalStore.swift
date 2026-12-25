import Foundation
import WimmDomain
import WimmInfrastructure

/// The evening note on disk: an ordinary `.md` library note with a `journal`
/// key in its sidecar. One note per evening; reopening finds it by
/// `journal.date`, never by creation time.
enum EveningJournalStore {
    static let metadataKey = "journal"

    struct Entry: Equatable {
        let file: URL
        var body: String
        /// `journal.digest.text`: the digest as last generated. Equal to the
        /// current "День" body means the owner has not touched it.
        var generatedDigest: String?
        var prompts: [String]
        var closedAt: Date?
    }

    // MARK: - Find / create

    /// The evening note for `day`, if one exists. Only `.md` notes stamped
    /// inside the evening's interval are opened, so this never scans the library.
    static func find(day: Date, directory: URL = FileStore.recordingsDirectory()) -> Entry? {
        let interval = EveningJournal.interval(for: day)
        let key = EveningJournal.dateKey(day)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let candidates = names.filter { $0.hasSuffix(".md") && $0.hasPrefix("Wimm_") }
            .map { directory.appendingPathComponent($0) }
            .filter { url in
                guard let date = FileStore.recordingDateFromFileName(url) else { return false }
                return interval.contains(date)
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for file in candidates {
            let metadata = readMetadata(file)
            guard let journal = metadata[metadataKey] as? [String: Any], journal["date"] as? String == key else { continue }
            return entry(file: file, metadata: metadata)
        }
        return nil
    }

    static func create(day: Date, now: Date = Date()) throws -> Entry {
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        let identity = RecordingIdentity(createdAt: now)
        let file = FileStore.newRecordingURL(identity: identity, extension: "md")
        let prompts = EveningJournal.prompts(for: day)
        let document = EveningJournal.Document(title: EveningJournal.title(for: day), sections: [])
        try Data(document.markdown.utf8).write(to: file, options: .atomic)
        try NoteChange.make("fields", ["set": [
            RecordingIdentity.metadataKey: identity.id.uuidString,
            "title": document.title,
            "origin": ["source": "studio-evening-journal"],
            metadataKey: [
                "date": EveningJournal.dateKey(day),
                "prompts": prompts,
                "source": EveningJournal.promptSource,
            ],
        ]], of: file, isNew: true)
        DeviceLocation.stampCurrent(for: file)
        return Entry(file: file, body: document.markdown, generatedDigest: nil, prompts: prompts, closedAt: nil)
    }

    static func reload(_ file: URL) -> Entry {
        entry(file: file, metadata: readMetadata(file))
    }

    // MARK: - Write

    /// Writes the body to the `.md` file, and to `noteCard.refined_text`
    /// when an editor or analysis already put one there (that is what the
    /// library shows as the body). Keeps a version in `NoteHistory`.
    static func save(body: String, previous: String, file: URL, digest: (text: String, notes: [String])? = nil,
                     history: NoteVersionStore = NoteVersionStore()) async throws {
        if body != previous {
            // Before anything is replaced, so that a save cut off anywhere loses no text. The file and
            // the card differ when another device's text arrived while the window was open, or when an
            // earlier save was cut off between them: the screen wins, the others stay in the history.
            for text in [fileText(file), reload(file).body, previous] where text != body {
                try history.keep(text, for: file)
            }
            try Data(body.utf8).write(to: file, options: .atomic)
        }
        var change: [String: Any] = [:]
        if body != previous { change["body"] = body }
        if let digest { change["digest"] = ["text": digest.text, "notes": digest.notes] }
        if !change.isEmpty { try NoteChange.make("journal", change, of: file) }
        if body != previous {
            await history.record(previous: previous, new: body, source: .manual, for: file)
        }
    }

    static func markClosed(_ file: URL) throws {
        try NoteChange.make("journal", ["is_closed": true], of: file)
    }

    // MARK: - Spoken answers

    /// `origin.source` of a spoken answer's own note.
    static let answerOriginSource = "studio-evening-answer"

    /// A spoken answer is its own audio note (one note = one media,
    /// 2026-11-09): an ordinary `Wimm_<time>_<id>.aac` in the library, with
    /// the identity sidecar seeded before capture like any Studio recording.
    /// The evening note links to it under the question; the question itself
    /// lives in the evening note (user decision 2026-11-09) and in the answer
    /// note only as provenance (`origin.journalPrompt`).
    static func newAnswerAudioURL(now: Date = Date()) throws -> URL {
        try FileStore.ensureDirectoryExists()
        try FileManager.default.createDirectory(at: FileStore.recordingsDirectory(), withIntermediateDirectories: true)
        let identity = RecordingIdentity(createdAt: now)
        let url = FileStore.newRecordingURL(identity: identity, extension: AudioFileSink.fileExtension)
        identity.persist(for: url)
        return url
    }

    /// Signs the answer's own note: where it came from, and the live text
    /// heard while recording. The text first: it is what must not be lost.
    static func recordAnswer(_ audio: URL, text: String, prompt: String, day: Date) throws {
        try NoteChange.make("answer", ["text": text], of: audio)
        try NoteChange.make("fields", ["merge": ["origin": [
            "source": answerOriginSource, "journalDate": EveningJournal.dateKey(day), "journalPrompt": prompt,
        ]]], of: audio)
        DeviceLocation.stampCurrent(for: audio)
    }

    /// The answer audio shown as inline players: answer notes the evening
    /// note links to under a question or "Мысли", in body order. Answers
    /// recorded before 2026-11-09 became notes of their own in the split
    /// migration (2026-11-21) and are linked from the body.
    static func answerAudio(of file: URL?, in document: EveningJournal.Document,
                            directory: URL = FileStore.recordingsDirectory()) -> [(url: URL, prompt: String)] {
        var result: [(url: URL, prompt: String)] = []
        for section in document.sections where !section.heading.isEmpty && section.heading != EveningJournal.digestHeading {
            for name in EveningJournal.orderedLinkedMetadataNames(in: section.body) {
                if let audio = audioNote(forMetadataName: name, in: directory) {
                    result.append((audio, section.heading))
                }
            }
        }
        return result
    }

    /// The audio file of the note whose sidecar is `name`, if it is an audio note.
    private static func audioNote(forMetadataName name: String, in directory: URL) -> URL? {
        guard name.hasSuffix(".meta.json") else { return nil }
        let base = String(name.dropLast(".meta.json".count))
        for ext in FileStore.supportedAudioExtensions.sorted() {
            let candidate = directory.appendingPathComponent(base).appendingPathExtension(ext)
            if !FileStore.isDerivedAudioFile(candidate), FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - Reading

    private static func readMetadata(_ file: URL) -> [String: Any] {
        let url = FileStore.metadataURL(forRecordingURL: file)
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return json
    }

    private static func fileText(_ file: URL) -> String {
        (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }

    private static func entry(file: URL, metadata: [String: Any]) -> Entry {
        let refined = (metadata["noteCard"] as? [String: Any])?["refined_text"] as? String
        let journal = metadata[metadataKey] as? [String: Any] ?? [:]
        let digest = journal["digest"] as? [String: Any]
        return Entry(
            file: file,
            body: refined ?? fileText(file),
            generatedDigest: digest?["text"] as? String,
            prompts: journal["prompts"] as? [String] ?? [],
            closedAt: (journal["closedAt"] as? String).flatMap { ISO8601.date(from: $0) }
        )
    }
}
