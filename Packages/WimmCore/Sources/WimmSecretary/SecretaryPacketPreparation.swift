import Foundation
import WimmInfrastructure

/// A packet for a pass, made by the Rust core (`src/prepare.rs`): which notes it carries, in full, with
/// the document's blocks and the questions that belong to them. Nothing is written and no model is asked.
extension SecretaryPacket {
    /// Which notes are offered.
    enum Offer: Encodable {
        /// What changed since the last pass.
        case changed
        /// These rows of the registry; a packet without one of them is refused.
        case samples(Set<String>)
        /// The registry's rows that nobody has read, without these.
        case unread(without: Set<String>)

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .changed: try value.encode("changed")
            case .samples(let ids): try value.encode(["samples": ids.sorted()])
            case .unread(let without): try value.encode(["unread": without.sorted()])
            }
        }
    }

    private struct Question: RustCoreRequest {
        let op = "secretary_packet"
        let `private` = PrivateMode.isEnabled
        let document: String, name: String, run: String, now: Int64
        let sourceBytes: Int, documentBytes: Int
        let offer: Offer, retry: Bool, maxSources: Int?, admitImages: Bool

        enum CodingKeys: String, CodingKey {
            case op, `private`, document, name, run, now, offer, retry
            case sourceBytes = "source_bytes", documentBytes = "document_bytes", maxSources = "max_sources", admitImages = "admit_images"
        }
    }

    private struct Answer: Decodable {
        struct Packet: Decodable {
            let payload: String, newSources: String
            let receipts: [SecretaryReadReceipt], previews: [String: SecretaryReadReceipt]
            let waiting: [Waiting]
            let document: Data, registry: Data, queue: Data
            enum CodingKeys: String, CodingKey { case payload, newSources = "new_sources", receipts, previews, waiting, document, registry, queue }
        }
        struct Waiting: Decodable {
            let file: String, changed: Double, markText: String?, markAnalysis: String?
            enum CodingKeys: String, CodingKey { case file, changed, markText = "mark_text", markAnalysis = "mark_analysis" }
        }
        let packet: Packet?, nothing: Bool?, refused: String?
    }

    /// Lists the core's own library and reads its marks. Not on the main thread.
    static func prepare(task: SecretaryTask, core: RustCore?, sourceByteLimit: Int = SecretaryPacketSettings.defaultKB * 1000,
                        documentByteLimit: Int = SecretaryPacket.documentBudget, offer: Offer = .changed,
                        retryUnfinished: Bool = false, maxSources: Int? = nil) throws -> SecretaryPacket {
        guard maxSources.map({ $0 > 0 }) ?? true else { throw Failure("Source count limit must be positive.") }
        guard sourceByteLimit > 0 else { throw Failure("Packet source budget must be positive.") }
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard task.kind == .pass, task.threads.isEmpty else {
            throw Failure("Packet passes require no open comment threads; use the regular agent workflow for comments.")
        }
        guard let core else { throw SecretaryCore.Failure.missing }
        let policy = try semanticPolicy(root: task.workspace.root)
        let answer: Answer = try core.call(Question(
            document: task.workspace.document.path, name: task.workspace.doc, run: task.id, now: Int64((task.createdAt.timeIntervalSince1970 * 1000).rounded(.down)),
            sourceBytes: sourceByteLimit, documentBytes: documentByteLimit, offer: offer, retry: retryUnfinished,
            maxSources: maxSources, admitImages: admitImagesForViewing))
        if let refused = answer.refused { throw Failure(refused) }
        guard let made = answer.packet else { throw SecretaryError.nothingToDo }
        guard let payload = try JSONSerialization.jsonObject(with: Data(made.payload.utf8)) as? [String: Any],
              let sources = payload["sources"] as? [[String: Any]],
              let newSources = try JSONSerialization.jsonObject(with: Data(made.newSources.utf8)) as? [[String: Any]] else {
            throw Failure("The core's packet has no sources.")
        }
        let texts = sources.compactMap { source in (source["source"] as? String).flatMap { id in (source["full_text"] as? String).map { (id, $0) } } }
        guard texts.count == sources.count, texts.count == made.receipts.count else { throw Failure("The core's packet has a source without text.") }
        return SecretaryPacket(task: task, documentData: made.document, registryData: made.registry, queueData: made.queue,
            blocks: blocks(String(decoding: made.document, as: UTF8.self)), selected: texts.map(\.0), receipts: made.receipts,
            newSources: newSources, fullSourcesByID: Dictionary(uniqueKeysWithValues: texts), payload: payload,
            system: editsContract + "\n" + policy, previewReceipts: made.previews,
            waiting: made.waiting.map {
                SecretaryWaitingNote(file: $0.file, changed: Date(timeIntervalSince1970: $0.changed / 1000), markText: $0.markText, markAnalysis: $0.markAnalysis)
            })
    }

    private static func semanticPolicy(root: URL) throws -> String {
        let own = root.appendingPathComponent(editsPolicyPath)
        let file = FileManager.default.fileExists(atPath: own.path) ? own : root.appendingPathComponent("secretary/protocol/packet.md")
        let policy = try String(contentsOf: file, encoding: .utf8)
        guard !policy.isEmpty, policy.utf8.count <= 32_000 else { throw Failure("Packet semantic policy is empty or exceeds 32 KB.") }
        return policy
    }
}
