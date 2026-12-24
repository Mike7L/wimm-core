import ArgumentParser
import Foundation
import WimmSecretary

extension Secretary {
    struct GeminiPacket: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "gemini", abstract: "Send a prepared format-2 packet through Gemini; preview by default")
        @Argument var runID: String
        @Flag(name: .long) var send = false
        @Flag(name: .long) var apply = false
        @Option(name: .long) var model = "gemini-3.8-flash"
        func run() async throws {
            guard send || !apply else { throw ValidationError("--apply requires --send") }
            let data = try await SecretaryPacketFiles.gemini(runID: runID, send: send, commit: apply, model: model, core: RustCoreLibrary.open())
            print(String(decoding: data, as: UTF8.self))
            let report = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            if let v = report?["validation"] as? [String: Any],
               v["accepted"] as? Bool != true || !(v["findings"] as? [String] ?? []).isEmpty { throw ExitCode(1) }
        }
    }
}
