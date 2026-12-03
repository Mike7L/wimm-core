import Foundation
import WimmInfrastructure

/// The tool-free packet secretary through Anthropic's Messages API with the owner's
/// key (`AnthropicKey`), paid per token. Plain HTTP, so it also runs where no CLI can
/// (the iPhone). The host still owns receipts, validation and all writes.
public struct ClaudeAPIExecutor: SecretaryExecutor {
    public static let executorName = "claude-api"
    /// Packet passes stay on Haiku for cost; another model is the owner's choice.
    public static let defaultModel = "claude-haiku-5-5"
    public static let efforts = ["low", "medium", "high"]

    public let name = ClaudeAPIExecutor.executorName
    private let session: URLSession
    private let apiKey: String?
    private let priceTable: @Sendable () -> PriceTable?

    public init(session: URLSession = .shared, apiKey: String? = nil,
                priceTable: @escaping @Sendable () -> PriceTable? = { ModelPricing.loadTable() }) {
        self.session = session; self.apiKey = apiKey; self.priceTable = priceTable
    }

    /// Dollar cost by the library's price table. Nil when the reply carries no counters
    /// or the model has no priced row: unknown is not zero.
    static func cost(usage: TokenUsage?, model: String, table: PriceTable?) -> Double? {
        guard let usage, usage.inputTokens != nil, let table,
              let price = SecretaryPacketCostEstimate.price(for: model, in: table) else { return nil }
        return ModelPricing.cost(usage: usage, model: model, table: PriceTable(version: table.version, models: [model: price]))?.total
    }

    public func run(_ request: SecretaryExecutionRequest,
                    onEvent: @escaping @Sendable (SecretaryEvent) -> Void) async throws -> SecretaryExecution {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard let system = request.systemPrompt, request.resumeSessionID == nil,
              let model = request.model, model.hasPrefix("claude-"),
              model.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }),
              request.effort.map({ Self.efforts.contains($0) }) ?? true else {
            throw SecretaryPacket.Failure("The Claude API requires a tool-free packet, a full claude-… model id and effort low, medium or high.")
        }
        let completion = ClaudeCompletion(model: model, operation: .agent, origin: "secretary.packet", session: session)
        // One call per attempt. The request is on disk before it is sent, the reply before it is read.
        let body = try JSONSerialization.data(
            withJSONObject: ClaudeCompletion.body(model: model, system: system, user: request.prompt, effort: request.effort),
            options: [.sortedKeys])
        try body.write(to: request.runDirectory.appendingPathComponent("request.json"), options: .atomic)
        let result = try await completion.run(system: system, user: request.prompt, effort: request.effort,
                                              timeout: request.timeout, apiKey: apiKey)
        try result.events.write(to: request.runDirectory.appendingPathComponent("provider-response.sse"), options: .atomic)
        let ok = result.stopReason == "end_turn" && !result.text.isEmpty
        let problem: String? = switch result.stopReason {
        case "end_turn": result.text.isEmpty ? "Claude returned no text" : nil
        case "max_tokens": "Claude's reply was cut at \(ClaudeCompletion.maxTokens) output tokens"
        case "refusal": "Claude declined the request"
        default: "Claude stopped with \(result.stopReason.isEmpty ? "no stop reason" : result.stopReason)"
        }
        return SecretaryExecution(exitStatus: ok ? 0 : 1, isError: !ok, finalText: result.text.isEmpty ? nil : result.text,
            costUSD: Self.cost(usage: result.usage, model: model, table: priceTable()),
            tokensIn: result.usage?.inputTokens, tokensOut: result.usage?.outputTokens,
            turns: 1, model: model, error: problem.map { "\($0); see provider-response.sse" })
    }
}
