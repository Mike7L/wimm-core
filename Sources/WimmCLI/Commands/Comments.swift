import ArgumentParser
import Foundation
import WimmInfrastructure

/// The secretary's side of document comments (`docs/Document_Comments.md`):
/// read the owner's comments and reactions with the text they point at, then
/// answer or close them. Only ever appends to the threads file; never edits
/// the document.
struct Comments: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "comments",
        abstract: "Read and answer comments on a Markdown document (Personal document window)",
        subcommands: [List.self, Reply.self, Status.self],
        defaultSubcommand: List.self
    )

    struct DocumentOption: ParsableArguments {
        @Argument(help: "The Markdown document the comments are on")
        var document: String

        var url: URL { URL(fileURLWithPath: (document as NSString).expandingTildeInPath).standardizedFileURL }

        func store() throws -> DocumentCommentStore {
            _ = try RustCoreLibrary.open()
            return try DocumentCommentStore(document: url)
        }

        func store(holding thread: String) async throws -> DocumentCommentStore {
            let store = try store()
            guard try await store.load().threads.contains(where: { $0.id == thread }) else {
                throw ValidationError("No thread \(thread) on \(store.doc) in \(store.fileURL.path).")
            }
            return store
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List threads with their section, quote and the block they land in")

        @OptionGroup var target: DocumentOption
        @Flag(name: .long, help: "Include resolved and dropped threads")
        var all = false
        @Flag(name: .long, help: "Only threads waiting for the secretary (open)")
        var pending = false
        @Flag(name: .long, help: "Print JSON")
        var json = false

        func run() async throws {
            let store = try target.store()
            let snapshot = try await store.load()
            // Only a document that is gone leaves its comments without a place. One that cannot be read is an error.
            let document = FileManager.default.fileExists(atPath: target.url.path) ? try await PersonalDocument(file: target.url) : nil
            let threads = snapshot.threads.filter { thread in
                if pending { return thread.status == .open }
                return all || !thread.status.isClosed
            }
            let placement = try await document?.place(threads) ?? [:]
            let items = threads.map { thread -> Item in
                let block = placement[thread.id].flatMap { document?.blocks[$0] }
                let reaction = thread.root.intent.flatMap(DocumentReaction.init(rawValue:))
                return Item(id: thread.id, status: thread.status.rawValue, kind: thread.root.kind.rawValue,
                            reaction: thread.root.reaction, instruction: reaction?.instruction,
                            section: thread.root.section, heading: thread.root.heading,
                            quote: thread.root.quote ?? "", text: thread.root.text,
                            block: block?.shown,
                            detached: block == nil, at: thread.root.at,
                            replies: thread.replies.map { reply in
                                .init(author: reply.author,
                                      text: (reply.text ?? "") + (reply.intent.flatMap(DocumentReaction.init(rawValue:)).map { " (\($0.emoji) \($0.instruction))" } ?? ""),
                                      status: reply.status, at: reply.at)
                            })
            }
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                print(String(decoding: try encoder.encode(items), as: UTF8.self))
            } else {
                print("\(store.fileURL.path) · doc \(store.doc) · \(items.count) thread(s)")
                for item in items {
                    print("")
                    print("[\(item.id)] \(item.status) · \(item.reaction.map { "\($0) \(item.instruction ?? "")" } ?? "comment") · \(item.heading ?? item.section ?? "—") · \(item.at)")
                    print("  quote: «\(item.quote)»")
                    if let text = item.text { print("  owner: \(text)") }
                    for reply in item.replies { print("  \(reply.author): \(reply.text)\(reply.status.map { " [\($0)]" } ?? "")") }
                    if item.detached { print("  DETACHED: the quoted text is no longer in the document") }
                    else if let block = item.block { print("  block: " + block.replacingOccurrences(of: "\n", with: "\n         ")) }
                }
            }
            if snapshot.skipped > 0 { FileHandle.standardError.write(Data("Skipped \(snapshot.skipped) invalid line(s) in the threads file.\n".utf8)) }
        }

        struct Item: Encodable {
            struct Reply: Encodable { let author: String; let text: String; let status: String?; let at: String }
            let id: String, status: String, kind: String
            let reaction: String?, instruction: String?
            let section: String?, heading: String?
            let quote: String, text: String?
            let block: String?, detached: Bool, at: String
            let replies: [Reply]
        }
    }

    struct Reply: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Append the secretary's reply to a thread")

        @OptionGroup var target: DocumentOption
        @Argument(help: "Thread id (c-…)")
        var thread: String
        @Option(name: .long, help: "Reply text")
        var text: String
        @Option(name: .long, help: "New status with the reply: answered (default), applied, resolved, dropped")
        var status: String = DocumentCommentStatus.answered.rawValue
        @Option(name: .long, help: "Author recorded on the reply")
        var author: String = DocumentCommentAuthor.secretary

        func run() async throws {
            guard let status = DocumentCommentStatus(rawValue: status), status != .open else {
                throw ValidationError("Status must be answered, applied, resolved or dropped.")
            }
            let store = try await target.store(holding: thread)
            try await store.reply(to: thread, text: text, author: author, status: status)
            print("Replied to \(thread) (\(status.rawValue)).")
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Change a thread's status without a reply")

        @OptionGroup var target: DocumentOption
        @Argument(help: "Thread id (c-…)")
        var thread: String
        @Argument(help: "open, answered, applied, resolved or dropped")
        var status: String
        @Option(name: .long, help: "Author recorded on the change")
        var author: String = DocumentCommentAuthor.secretary

        func run() async throws {
            guard let status = DocumentCommentStatus(rawValue: status) else {
                throw ValidationError("Unknown status \(self.status).")
            }
            let store = try await target.store(holding: thread)
            try await store.setStatus(status, of: thread, author: author)
            print("\(thread) → \(status.rawValue).")
        }
    }
}
