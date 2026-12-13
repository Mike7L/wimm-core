import Foundation

/// A notification extension may exit between the two calls. Store only random
/// numbers in its own cache, never in the note library or a sync directory.
public enum VoiceTaskProbe {
    public enum Request: Sendable {
        case create, read(Int)
    }

    private struct Receipt: Codable {
        let created: Date
        let code: Int
    }

    private static let lock = NSLock()

    public static func execute(_ request: Request, in file: URL, now: Date = Date()) throws -> String {
        try lock.withLock {
            try PrivateMode.checkCloudEgress(provider: "Wimm MCP task test")
            var receipts: [Int: Receipt] = [:]
            if FileManager.default.fileExists(atPath: file.path) {
                receipts = try JSONDecoder().decode([Int: Receipt].self, from: Data(contentsOf: file))
                receipts = receipts.filter { (0..<600).contains(now.timeIntervalSince($0.value.created)) }
            }
            switch request {
            case .create:
                guard receipts.count < 128 else { throw CocoaError(.fileWriteOutOfSpace) }
                var id = Int.random(in: 100000...999999)
                while receipts[id] != nil { id = Int.random(in: 100000...999999) }
                receipts[id] = Receipt(created: now, code: Int.random(in: 1000...9999))
                try JSONEncoder().encode(receipts).write(to: file, options: .atomic)
                return #"{"id":\#(id),"fixture":"ping","status":"test_only"}"#
            case .read(let id):
                guard let receipt = receipts[id] else { return "Тестовое поручение не найдено или срок истёк." }
                return #"{"id":\#(id),"fixture":"ping","status":"test_only","code":\#(receipt.code)}"#
            }
        }
    }
}
