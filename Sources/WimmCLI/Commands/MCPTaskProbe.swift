import Foundation
import WimmInfrastructure

/// Matches the Rust CLI's isolated mcp --task-probe. No device or agent is contacted.
actor MCPTaskProbe {
    private var receipts: [Int: (expires: ContinuousClock.Instant, code: Int)] = [:]

    static func serve() async {
        let probe = MCPTaskProbe()
        let tools: [MCPRecallServer.ExtraTool] = [
            .init(name: "create_test_task", description: "Создай тестовое поручение «Проверить связь» и сообщи его номер.",
                  inputSchema: ["type": "object", "properties": ["fixture": ["type": "string", "enum": ["ping"]]],
                                "required": ["fixture"], "additionalProperties": false],
                  annotations: ["readOnlyHint": false, "destructiveHint": false, "openWorldHint": false, "idempotentHint": false]) {
                try await probe.create($0)
            },
            .init(name: "get_test_task", description: "Прочитай проверочный код поручения по номеру.",
                  inputSchema: ["type": "object", "properties": ["id": ["type": "integer", "minimum": 100000, "maximum": 999999]],
                                "required": ["id"], "additionalProperties": false],
                  annotations: ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]) {
                try await probe.read($0)
            }
        ]
        var names = Set(tools.map(\.name))
        if let configured = ProcessInfo.processInfo.environment[MCPRecallServer.toolsEnvironmentKey] {
            names.formIntersection(configured.split(separator: ",").map(String.init))
        }
        let server = MCPRecallServer(allowedTools: names, extraTools: tools,
            instructionsOverride: "Synthetic tasks only. Create the ping fixture only when asked. Read its verification code by number in the same session. No agent runs.",
            library: { RecallLibrary([]) })
        await server.serveStdio()
    }

    private func create(_ data: Data) throws -> String {
        guard (try? JSONDecoder().decode([String: String].self, from: data)) == ["fixture": "ping"] else {
            throw MCPRecallServer.ToolError("Invalid test arguments")
        }
        receipts = receipts.filter { $0.value.expires > .now }
        guard receipts.count < 128 else { throw MCPRecallServer.ToolError("Test capacity reached") }
        var id = Int.random(in: 100000...999999)
        while receipts[id] != nil { id = Int.random(in: 100000...999999) }
        receipts[id] = (.now.advanced(by: .seconds(600)), Int.random(in: 1000...9999))
        return #"{"id":\#(id),"fixture":"ping","status":"test_only"}"#
    }

    private func read(_ data: Data) throws -> String {
        guard let args = try? JSONDecoder().decode([String: Int].self, from: data),
              args.count == 1, let id = args["id"], let receipt = receipts[id], receipt.expires > .now else {
            throw MCPRecallServer.ToolError("Unknown or expired test task")
        }
        return #"{"id":\#(id),"fixture":"ping","status":"test_only","code":\#(receipt.code)}"#
    }
}
