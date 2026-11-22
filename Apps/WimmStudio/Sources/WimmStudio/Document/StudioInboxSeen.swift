import CryptoKit
import Foundation
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure

/// What the owner has already looked at, kept per document outside the
/// workspace: a copy of the document as last marked read, the paragraphs
/// ticked off one by one since, and when thread replies were last seen.
struct StudioInboxSeen: Codable, Equatable {
    var seenBlocks: Set<String> = []
    var repliesSeenAt: String?
    var questionsSeen: Set<Int> = []
    var answers: [Int: Answer]?

    struct Answer: Codable, Equatable {
        let question: StudioInbox.Question
        let text: String
    }

    static func directory(for document: URL) -> URL {
        let key = SHA256.hash(data: Data(document.standardizedFileURL.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return StoragePaths.baseDirectory().appendingPathComponent("AgentState/StudioInbox/\(key)", isDirectory: true)
    }

    static func snapshotURL(for document: URL) -> URL { directory(for: document).appendingPathComponent("seen.md") }
    static func stateURL(for document: URL) -> URL { directory(for: document).appendingPathComponent("seen.json") }

    static func load(for document: URL) -> StudioInboxSeen {
        guard let data = try? Data(contentsOf: stateURL(for: document)),
              let value = try? JSONDecoder().decode(StudioInboxSeen.self, from: data) else { return StudioInboxSeen() }
        return value
    }

    func save(for document: URL) {
        try? FileManager.default.createDirectory(at: Self.directory(for: document), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.stateURL(for: document), options: .atomic) }
    }
}
