import ArgumentParser
import Foundation
import WimmSecretary

extension Secretary {
    struct ClaudeAPI: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "claude-api", abstract: "Run a prepared packet through Anthropic's Messages API with the owner's key (paid per token); preview by default")
        @Argument var runID: String
        @Option(name: .long, help: "Full model id") var model = SecretaryModel.defaultAPIModel
        @Option(name: .long, help: "low, medium or high; default: the model's own") var effort: String?
        @Option(name: .long, help: "Dollar ceiling for this packet") var budget = 1.0
        @Flag(name: .long) var send = false
        @Flag(name: .long) var apply = false
        func run() async throws {
            guard send || !apply else { throw ValidationError("--apply requires --send") }
            let ask = try SecretaryAsk(core: RustCoreLibrary.open(), model: SecretaryModel(.claudeAPI, model: model, effort: effort, budgetUSD: budget))
            try Secretary.report(await ask.session(runID, send: send, commit: apply))
        }
    }
}
