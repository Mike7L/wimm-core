import CryptoKit
import Foundation
import WimmDomain

/// A note saved through the phone relay. The caller may lose the reply and
/// ask again, so the same title and text within `window` is the same note.
/// The receipts file holds hashes, ids and file names, never note text.
/// A task draft is such a note with one more `origin` key (`PhoneTaskDraft`).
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

    /// A note in the library. Like a task draft it leaves a hand-off, so
    /// `upload(id:)` or the app's next sync pass sends it.
    public static func save(_ request: Request) throws -> Receipt {
        let saved = try write(request, directory: FileStore.recordingsDirectory(), receipts: receipts,
                              now: Date(), isPrivate: { PrivateMode.isEnabled })
        if saved.fresh { leaveHandoff(for: saved.file) }
        return saved.receipt
    }

    public static func save(_ request: Request, directory: URL, receipts: URL, now: Date = Date(),
                            isPrivate: () -> Bool = { false }) throws -> Receipt {
        try write(request, directory: directory, receipts: receipts, now: now, isPrivate: isPrivate).receipt
    }

    /// The phone's own switch for task drafts is off.
    public struct DraftDisabled: Error {
        public init() {}
    }

    /// A task draft (`PhoneTaskDraft`) in the library. It leaves a hand-off,
    /// as the share extension does for a note it could not send; the
    /// notification extension then sends the note with `upload(id:)`. Neither
    /// touches the ledger.
    public static func saveTaskDraft(text: String, client: String?, allowed: () -> Bool) throws -> PhoneTaskDraft.Reply {
        let saved = try draft(text: text, client: client, allowed: allowed,
                              directory: FileStore.recordingsDirectory(), receipts: receipts,
                              now: Date(), isPrivate: { PrivateMode.isEnabled })
        if saved.fresh { leaveHandoff(for: saved.file) }
        return PhoneTaskDraft.Reply(saved.receipt, delivery: PhoneTaskDraft.Reply.uploadsNow)
    }

    /// "Queue it" for the app's sync pass, once per note: only the call that
    /// wrote the file leaves it. A repeat finds the hand-off still waiting, or
    /// the app has taken the note over and it is the ledger's.
    private static func leaveHandoff(for file: URL) {
        // `recordingId` is already the sync id; `ensureSyncID` would rewrite the sidecar.
        guard let id = RecordingSyncMetadata.readSyncID(for: file),
              !ShareUploadHandoff.waiting(for: id.rawValue).exists else { return }
        try? ShareUploadHandoff(syncId: id.rawValue, relativePath: FileStore.relativePath(for: file)).write()
    }

    /// Sends a note this device saved through the relay to iCloud now, so the
    /// Mac has it without the app being opened. For the notification
    /// extension, after its reply to the relay: false when the note is not
    /// one of the last saved, in private mode, or when iCloud did not take it
    /// within `seconds`; the hand-off then stays for the app. Only a note
    /// whose hand-off still waits without a change tag is sent: one already
    /// sent answers true, one the app has taken over answers false, and
    /// neither is sent again.
    public static func upload(id: String, transport: any CloudRecordingSyncTransport,
                              within seconds: TimeInterval,
                              directory: URL = FileStore.recordingsDirectory(),
                              receipts: URL = VoiceNoteCreate.receipts) async -> Bool {
        let target = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let entry = load(receipts).last(where: { $0.note?.lowercased() == target }) else { return false }
        let file = directory.appendingPathComponent(entry.file)
        guard FileManager.default.fileExists(atPath: file.path),
              (try? PrivateMode.checkCloudEgress(provider: "iCloud")) != nil,
              let syncId = RecordingSyncMetadata.readSyncID(for: file) else { return false }
        let waiting = ShareUploadHandoff.waiting(for: syncId.rawValue)
        if waiting.uploaded { return true }
        guard waiting.exists else { return false }
        return await ShareUploadHandoff.upload(noteURL: file, transport: transport, from: "relay", within: seconds)
    }

    /// The same draft in a test place: nothing carries it anywhere.
    public static func saveTaskDraft(text: String, client: String?, allowed: () -> Bool,
                                     directory: URL, receipts: URL, now: Date = Date(),
                                     isPrivate: () -> Bool = { false }) throws -> PhoneTaskDraft.Reply {
        let saved = try draft(text: text, client: client, allowed: allowed, directory: directory,
                              receipts: receipts, now: now, isPrivate: isPrivate)
        return PhoneTaskDraft.Reply(saved.receipt, delivery: PhoneTaskDraft.Reply.testOnly)
    }

    private static func draft(text: String, client: String?, allowed: () -> Bool, directory: URL,
                              receipts: URL, now: Date,
                              isPrivate: () -> Bool) throws -> (receipt: Receipt, file: URL, fresh: Bool) {
        let clean = PhoneTaskDraft.normalized(text)
        var origin = ["kind": PhoneTaskDraft.kind]
        if let client, PhoneTaskDraft.clients.contains(client) { origin["client"] = client }
        // A refused text never gets past `refusal`, so its stand-in is never written.
        let saved = try write(Request(title: PhoneTaskDraft.title(for: clean ?? ""), markdown: clean ?? ""),
                              salt: PhoneTaskDraft.kind, extraOrigin: origin, directory: directory,
                              receipts: receipts, now: now, isPrivate: isPrivate) {
            guard allowed() else { return DraftDisabled() }
            guard clean != nil else { return CocoaError(.coderInvalidValue) }
            return nil
        }
        // A sidecar another writer made first is kept as it is and carries no
        // `kind`: Studio would never offer that note, so it is not a saved draft.
        guard let sidecar = RecallSidecar.load(forRecordingURL: saved.file)?.sidecar,
              sidecar.originChannel == channel, sidecar.originKind == PhoneTaskDraft.kind
        else {
            // Without its receipt the same text is saved anew, not answered with this note again.
            try? locked(receipts) { try store(load(receipts).filter { $0.note != saved.receipt.id }, receipts) }
            throw CocoaError(.fileWriteUnknown)
        }
        return saved
    }

    /// `salt` keeps a draft and a note with the same words apart; without one
    /// the hash is what it always was. `refusal` is asked under the lock,
    /// after private mode. `fresh` is false when the note was already on disk.
    private static func write(_ request: Request, salt: String? = nil, extraOrigin: [String: String] = [:],
                              directory: URL, receipts: URL, now: Date, isPrivate: () -> Bool,
                              refusal: () -> Error? = { nil }) throws -> (receipt: Receipt, file: URL, fresh: Bool) {
        let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = Data(request.markdown.utf8)
        var hasher = SHA256()
        hasher.update(data: Data(title.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: body)
        if let salt {
            hasher.update(data: Data([0]))
            hasher.update(data: Data(salt.utf8))
        }
        let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        return try locked(receipts) {
            if isPrivate() { throw PrivateModeError.cloudRequestRefused("a relayed note") }
            if let refused = refusal() { throw refused }
            var entries = load(receipts)
            var entry: Entry?
            if let index = entries.firstIndex(where: {
                $0.hash == hash && (0..<window).contains(now.timeIntervalSince($0.created))
            }) {
                let found = entries[index]
                let file = directory.appendingPathComponent(found.file)
                if let id = found.note {
                    if FileManager.default.fileExists(atPath: file.path) {
                        return (Receipt(id: id, created: found.created, bytes: body.count, repeated: true), file, false)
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
                date: current.created, identity: identity, channel: channel, extraOrigin: extraOrigin)
            guard try Data(contentsOf: file) == body,
                  FileManager.default.fileExists(atPath: FileStore.metadataURL(forRecordingURL: file).path)
            else { throw CocoaError(.fileWriteUnknown) }

            current.file = file.lastPathComponent
            current.note = file.stableUUID.uuidString
            entries[entries.count - 1] = current
            try store(entries, receipts)
            return (Receipt(id: current.note!, created: current.created, bytes: body.count,
                            repeated: entry != nil), file, true)
        }
    }

    /// A saved note in the form in which the relay gives it to the assistant.
    public struct Saved: Encodable, Sendable, Equatable {
        public let id: String
        public let date: Date
        public let text: String
        public let truncated: Bool
    }

    /// The saved note by its full id, read from its file: the search snapshot
    /// is rebuilt only when the app is next opened.
    public static func note(id: String, directory: URL = FileStore.recordingsDirectory(),
                            receipts: URL = VoiceNoteCreate.receipts) -> Saved? {
        let target = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let entry = load(receipts).last(where: { $0.note?.lowercased() == target }),
              let id = entry.note,
              let data = try? Data(contentsOf: directory.appendingPathComponent(entry.file))
        else { return nil }
        var end = min(data.count, 12_000)
        while end > 0, end < data.count, data[end] & 0xC0 == 0x80 { end -= 1 }
        return Saved(id: id, date: entry.created, text: String(decoding: data.prefix(end), as: UTF8.self),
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
