import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure

struct Meta: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Metadata tools",
        subcommands: [MetaBackfillText.self, MetaLinkConversation.self]
    )
}

struct MetaLinkConversation: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "link-conversation",
        abstract: "Link a note's sidecar to the conversation and document section it replied to"
    )

    @Argument(help: "Recording file name or path")
    var file: String

    @Option(name: .long, help: "Origin source identifier (e.g. shoulders-conversation)")
    var source: String = "shoulders-conversation"

    @Option(name: .long, help: "Document relative path")
    var doc: String?

    @Option(name: .long, help: "Document section id")
    var section: String?

    @Option(name: .long, help: "Document section heading")
    var heading: String?

    @Option(name: .long, help: "Conversation session id")
    var conversationId: String?

    @Option(name: .long, help: "Relative path to the conversation transcript file")
    var conversationFile: String?

    @Option(name: .long, help: "Preceding dialogue turn(s) the user replied to")
    var prompt: String?

    func run() async throws {
        let expanded = (file as NSString).expandingTildeInPath
        let url: URL
        if expanded.contains("/") {
            url = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            url = FileStore.recordingsDirectory().appendingPathComponent(expanded)
        }
        try RustCoreLibrary.openToWrite([url])
        try RecallSidecar.linkConversation(
            forRecordingURL: url,
            source: source,
            doc: doc,
            section: section,
            heading: heading,
            conversationId: conversationId,
            conversationFile: conversationFile,
            prompt: prompt
        )
    }
}
