import CryptoKit
import Foundation
import WimmDomain

/// A note saved through the phone relay. The caller may lose the reply and
/// ask again, so the same title and text within `window` is the same note.
/// The receipts file holds hashes, ids and file names, never note text.
public enum VoiceNoteCreate {
    public struct Request: Decodable, Sendable {
        public var title: String
        public var markdown: String
        public init(title: String, markdown: String) {
            self.title = title
            self.markdown = markdown
        }
    }

    public struct Receipt: Encodable, Sendable, Equatable {
        public let status = "saved"
        public let id: String
        public let created: Date
        public let bytes: Int
        /// True when this call found the note an earlier call saved.
        public let repeated: Bool
    }

    static let window: TimeInterval = 600
    static let kept = 20
    public static let channel = "phone-relay"

    private struct Entry: Codable {
        let hash: String
        let recording: UUID
        let created: Date
        var file: String
        /// The recall id, set once the note is on disk with its sidecar.
        var note: String?
    }

    public static var receipts: URL {
        StoragePaths.baseDirectory().appendingPathComponent("Cache/VoiceCreate/receipts.json")
    }

    public static func save(_ request: Request) throws -> Receipt {
        try save(request, directory: FileStore.recordingsDirectory(), receipts: receipts,
                 isPrivate: { PrivateMode.isEnabled })
    }

    public static func save(_ request: Request, directory: URL, receipts: URL, now: Date = Date(),
                            isPrivate: () -> Bool = { false }) throws -> Receipt {
        let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Data(request.markdown.utf8)
        var hasher = SHA256()
        hasher.update(data: Data(title.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: body)
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        return try locked(receipts) {
            if isPrivate() { throw PrivateModeError.cloudRequestRefused("a relayed note") }
            var entries = load(receipts)
            var entry: Entry?
            if let index = entries.firstIndex(where: {
                $0.hash == hash && (0..<window).contains(now.timeIntervalSince($0.created))
            }) {
                let found = entries[index]
                let file = directory.appendingPathComponent(found.file)
                if let id = found.note {
                    if FileManager.default.fileExists(atPath: file.path) {
                        return Receipt(id: id, created: found.created, bytes: body.count, repeated: true)
                    }
                    // Deleted since: a new request is a new note with a new identity.
                    entries.remove(at: index)
                } else {
                    entry = found
                    entries.remove(at: index)
                }
            }
            // The reservation is on disk before the note, so a process that
            // dies in between is finished by the next call, not duplicated.
            var current = entry ?? {
                let identity = RecordingIdentity(createdAt: now)
                return Entry(hash: hash, recording: identity.id, created: now,
                             file: identity.fileName(extension: "md", idLength: 32), note: nil)
            }()
            entries.append(current)
            try store(entries, receipts)

            let identity = RecordingIdentity(id: current.recording, createdAt: current.created)
            let file = try MarkdownNoteCapture.save(
                title: title, markdown: request.markdown, directory: directory,
                date: current.created, identity: identity, channel: channel)
            guard try Data(contentsOf: file) == body,
                  FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path)
            else { throw CocoaError(.fileWriteUnknown) }

            current.file = file.lastPathComponent
            current.note = file.stableUUID.uuidString
            entries[entries.count - 1] = current
            try store(entries, receipts)
            return Receipt(id: current.note!, created: current.created, bytes: body.count,
                           repeated: entry != nil)
        }
    }

    /// The saved note by its full id, read from its file: the search snapshot
    /// is rebuilt only when the app is next opened.
    public static func note(id: String, directory: URL = FileStore.recordingsDirectory(),
                            receipts: URL = VoiceNoteCreate.receipts) -> VoiceNoteSearch.NoteDetail? {
        let target = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let entry = load(receipts).last(where: { $0.note?.lowercased() == target }),
              let id = entry.note,
              let data = try? Data(contentsOf: directory.appendingPathComponent(entry.file))
        else { return nil }
        var end = min(data.count, 12_000)
        while end > 0, end < data.count, data[end] & 0xC0 == 0x80 { end -= 1 }
        return VoiceNoteSearch.NoteDetail(id: id, date: entry.created,
                                          text: String(decoding: data.prefix(end), as: UTF8.self),
                                          truncated: end < data.count)
    }

    private static func load(_ file: URL) -> [Entry] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return (try? decoder.decode([Entry].self, from: data)) ?? []
    }

    private static func store(_ entries: [Entry], _ file: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try encoder.encode(Array(entries.suffix(kept)))
            .write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// The app and its notification extension are two processes.
    private static func locked<T>(_ file: URL, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileLocking) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}
