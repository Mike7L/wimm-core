import ArgumentParser
import Foundation
import WimmSecretary

extension Secretary {
    /// Prints the report of a file session and ends with 1 when its answer was not accepted whole.
    static func report(_ data: Data) throws {
        print(String(decoding: data, as: UTF8.self))
        let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        if let validation = report?["validation"] as? [String: Any],
           validation["accepted"] as? Bool != true || !(validation["findings"] as? [String] ?? []).isEmpty { throw ExitCode(1) }
    }

    struct ClaudePacket: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "claude", abstract: "Send a prepared format-2 packet to Haiku; preview by default")
        @Argument var runID: String
        @Flag(name: .long) var send = false
        @Flag(name: .long) var apply = false
        @Option(name: .long, help: "Reasoning effort: low, medium or high") var effort = "high"
        func run() async throws {
            guard send || !apply else { throw ValidationError("--apply requires --send") }
            guard ["low", "medium", "high"].contains(effort) else { throw ValidationError("--effort must be low, medium or high") }
            let model = SecretaryModel(.claudeCode, program: ClaudeCodeExecutor.locate(), model: "haiku", effort: effort, budgetUSD: 1)
            try Secretary.report(await SecretaryAsk(core: RustCoreLibrary.open(), model: model).session(runID, send: send, commit: apply))
        }
    }
}
