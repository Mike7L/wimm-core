import Foundation
import UserNotifications
import WimmInfrastructure

final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var completion: ((String) -> Void)?
    private var worker: Task<Void, Never>?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler handler: @escaping (UNNotificationContent) -> Void) {
        guard let id = request.content.userInfo["req_id"] as? String,
              (16...64).contains(id.utf8.count), id.utf8.allSatisfy({ (65...90).contains($0) || (50...55).contains($0) }),
              let banner = request.content.mutableCopy() as? UNMutableNotificationContent else {
            handler(request.content)
            return
        }
        lock.withLock {
            completion = { message in
                banner.body = message
                handler(banner)
            }
            worker = Task {
                let message = await Self.process(id)
                self.finish(message)
            }
        }
    }

    override func serviceExtensionTimeWillExpire() { finish("MCP · время истекло") }

    private func finish(_ message: String) {
        let deliver = lock.withLock {
            let callback = completion
            completion = nil
            worker?.cancel()
            worker = nil
            return callback
        }
        deliver?(message)
    }

    private static func process(_ id: String) async -> String {
        guard let relay = PhoneRelay.current() else { return "MCP · поиск выключен" }
        let url = relay.endpoint.appendingPathComponent("req").appendingPathComponent(id)
        let session = URLSession(configuration: .ephemeral, delegate: RelayNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func transfer(_ reply: [String:String]? = nil) async throws -> Data {
            try Task.checkCancellation()
            guard PhoneRelay.current() == relay else { throw CancellationError() }
            var req = URLRequest(url: reply == nil ? url : url.appendingPathComponent("reply"), timeoutInterval: 4)
            req.setValue("Bearer " + relay.secret, forHTTPHeaderField: "Authorization")
            if let reply {
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONEncoder().encode(reply)
            }
            try PrivateMode.checkCloudEgress(provider: "Wimm MCP")
            let (bytes, response) = try await session.bytes(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == (reply == nil ? 200 : 204)
            else { throw URLError(.badServerResponse) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < 4096 else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return data
        }
        do {
            let data = try await transfer()
            let args = try JSONDecoder().decode(VoiceNoteSearch.Request.self, from: data)
            guard PhoneRelay.current() == relay else { throw CancellationError() }
            let text: String
            let status: String
            if relay.fixture {
                text = "[PHONE-TEST] Выдуманная заметка. У зелёной калитки семь ступеней."
                status = "MCP · тест iPhone"
            } else {
                let hits = try VoiceNoteSearch.search(args)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                text = String(decoding: try encoder.encode(hits), as: UTF8.self)
                status = "MCP · найдено \(hits.count)"
            }
            _ = try await transfer(["text": text])
            return status
        } catch {
            if PrivateMode.isEnabled || PrivateMode.isRefusal(error) { return "MCP · приватный режим" }
            _ = try? await transfer(["error": "search_unavailable"])
            if let error = error as? CocoaError {
                switch error.code {
                case .fileReadNoSuchFile, .fileNoSuchFile:
                    return "MCP · откройте Wimm и дождитесь снимка библиотеки"
                case .fileReadNoPermission:
                    return "MCP · нет доступа к снимку. Откройте Wimm"
                default: break
                }
            }
            return "MCP · поиск не выполнен"
        }
    }
}
