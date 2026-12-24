import Foundation

/// The one place that opens a connection to a model provider
/// (`scripts/tests/test_model_requests.py` finds any other). Private mode is asked
/// last, right before the connection: it may have been switched on after the
/// request was built. A cancelled task cancels its request.
extension LLMTransport {
    /// The whole reply at once.
    public static func send(
        _ request: URLRequest, provider: String, session: URLSession = .shared
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: provider)
        return try await session.data(for: request)
    }

    /// The reply line by line, as it arrives. Lines already on their way are paid
    /// for, so private mode does not cut them off.
    public static func stream(
        _ request: URLRequest, provider: String, session: URLSession = .shared
    ) async throws -> (ByteLines<URLSession.AsyncBytes>, URLResponse) {
        try Task.checkCancellation()
        try PrivateMode.checkCloudEgress(provider: provider)
        let (bytes, response) = try await session.bytes(for: request)
        return (ByteLines(bytes), response)
    }

    /// Takes a recording back from Google. Nothing of the user's leaves with this,
    /// so neither private mode nor a cancelled task stops it. A cancelled task does
    /// not wait for the answer.
    static func deleteUploadedGeminiFile(named name: String, key: String, session: URLSession) async {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(name)") else { return }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "DELETE"
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        let removal = Task.detached { [request] in _ = try? await session.data(for: request) }
        if !Task.isCancelled { await removal.value }
    }
}

/// Lines end with LF or CRLF only, and empty ones are left out. Foundation's
/// `lines` also ends one at U+2028, U+2029 and U+0085, which may stand inside a
/// JSON string: the event then falls apart and is lost.
public struct ByteLines<Base: AsyncSequence>: AsyncSequence where Base.Element == UInt8 {
    public typealias Element = String
    private let base: Base

    public init(_ base: Base) { self.base = base }

    public func makeAsyncIterator() -> Iterator { Iterator(base: base.makeAsyncIterator()) }

    public struct Iterator: AsyncIteratorProtocol {
        fileprivate var base: Base.AsyncIterator

        public mutating func next() async throws -> String? {
            var line: [UInt8] = []
            while let byte = try await base.next() {
                if byte != 0x0A { line.append(byte); continue }
                if let text = Self.text(line) { return text }
                line.removeAll(keepingCapacity: true)
            }
            return Self.text(line)
        }

        private static func text(_ line: [UInt8]) -> String? {
            let line = line.last == 0x0D ? line.dropLast() : line[...]
            return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
        }
    }
}
