import Foundation
import UserNotifications
import WimmInfrastructure
import WimmSecretary

final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var completion: ((String) -> Void)?
    private var worker: Task<Void, Never>?

    private enum RelayJob: Decodable {
        case probe(VoiceTaskProbe.Request)
        case searchNotes(VoiceNoteSearch.Request)
        case recentNotes(VoiceNoteSearch.RecentRequest)
        case getNote(VoiceNoteSearch.NoteRequest)
        case createNote(VoiceNoteCreate.Request)
        case documentOutline(VoiceDocumentSearch.OutlineRequest)
        case documentSection(VoiceDocumentSearch.SectionRequest)
        case documentFind(VoiceDocumentSearch.FindRequest)
        case documentOpenItems(VoiceDocumentSearch.OpenItemsRequest)

        enum CodingKeys: String, CodingKey {
            case tool
            case arguments
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let tool = try container.decode(String.self, forKey: .tool)
            switch tool {
            case "create_test_task":
                guard try container.decode([String: String].self, forKey: .arguments) == ["fixture": "ping"]
                else { throw CocoaError(.coderInvalidValue) }
                self = .probe(.create)
            case "get_test_task":
                let args = try container.decode([String: Int].self, forKey: .arguments)
                guard args.count == 1, let id = args["id"], (100000...999999).contains(id)
                else { throw CocoaError(.coderInvalidValue) }
                self = .probe(.read(id))
            case "search_notes":
                self = .searchNotes(try container.decode(VoiceNoteSearch.Request.self, forKey: .arguments))
            case "recent_notes":
                self = .recentNotes(try container.decode(VoiceNoteSearch.RecentRequest.self, forKey: .arguments))
            case "get_note":
                self = .getNote(try container.decode(VoiceNoteSearch.NoteRequest.self, forKey: .arguments))
            case "create_note":
                self = .createNote(try container.decode(VoiceNoteCreate.Request.self, forKey: .arguments))
            case "document_outline":
                self = .documentOutline(try container.decode(VoiceDocumentSearch.OutlineRequest.self, forKey: .arguments))
            case "document_section":
                self = .documentSection(try container.decode(VoiceDocumentSearch.SectionRequest.self, forKey: .arguments))
            case "document_find":
                self = .documentFind(try container.decode(VoiceDocumentSearch.FindRequest.self, forKey: .arguments))
            case "document_open_items":
                self = .documentOpenItems(try container.decode(VoiceDocumentSearch.OpenItemsRequest.self, forKey: .arguments))
            default:
                throw DecodingError.dataCorruptedError(forKey: .tool, in: container, debugDescription: "Unknown relay tool")
            }
        }
    }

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
                // Only a job can be long: it may carry a whole note to save.
                guard data.count < (reply == nil ? 262_144 : 8192) else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return data
        }
        var creating = false
        do {
            let data = try await transfer()
            let job = try JSONDecoder().decode(RelayJob.self, from: data)
            guard PhoneRelay.current() == relay else { throw CancellationError() }
            if case .createNote = job {
                creating = true
                guard PhoneRelay.canCreate else {
                    _ = try? await transfer(["error": "create_disabled"])
                    return "MCP · сохранение заметок выключено"
                }
            }
            let (text, status) = try execute(job, fixture: relay.fixture)
            do {
                _ = try await transfer(["text": text])
            } catch {
                // The note is on disk; only the confirmation was lost.
                if creating, !PrivateMode.isEnabled { return "MCP · заметка сохранена, подтверждение не дошло" }
                throw error
            }
            return status
        } catch {
            if PrivateMode.isEnabled || PrivateMode.isRefusal(error) { return "MCP · приватный режим" }
            if creating {
                _ = try? await transfer(["error": "save_failed"])
                return "MCP · заметка не сохранена"
            }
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

    private static func execute(_ job: RelayJob, fixture: Bool) throws -> (text: String, status: String) {
        func probe(_ request: VoiceTaskProbe.Request) throws -> (String, String) {
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
            let file = cache.appendingPathComponent("wimm-test-receipts.json")
            return (try VoiceTaskProbe.execute(request, in: file), "MCP · тест поручения")
        }
        /// Without a test place the note goes to the library.
        func create(_ request: VoiceNoteCreate.Request, test: (notes: URL, receipts: URL)? = nil) throws -> (String, String) {
            let receipt = try test.map {
                try VoiceNoteCreate.save(request, directory: $0.notes, receipts: $0.receipts,
                                         isPrivate: { PrivateMode.isEnabled })
            } ?? VoiceNoteCreate.save(request)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let title = request.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)
            return (String(decoding: try encoder.encode(receipt), as: UTF8.self),
                    receipt.repeated ? "MCP · заметка уже сохранена: \(title)" : "MCP · сохранена заметка: \(title)")
        }
        if fixture {
            // Invented notes stay in the extension's own cache, outside the library.
            let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
            let notes = cache.appendingPathComponent("wimm-test-notes", isDirectory: true)
            let receipts = cache.appendingPathComponent("wimm-test-notes.json")
            switch job {
            case .probe(let request): return try probe(request)
            case .createNote(let request):
                return try create(request, test: (notes, receipts))
            case .getNote(let args):
                if let saved = VoiceNoteCreate.note(id: args.id, directory: notes, receipts: receipts) {
                    let encoder = JSONEncoder()
                    encoder.dateEncodingStrategy = .iso8601
                    return (String(decoding: try encoder.encode(saved), as: UTF8.self), "MCP · тест iPhone")
                }
                return ("[PHONE-TEST] Полный текст выдуманной заметки: у зелёной калитки семь ступеней.", "MCP · тест iPhone")
            case .searchNotes:
                return ("[PHONE-TEST] Выдуманная заметка. У зелёной калитки семь ступеней.", "MCP · тест iPhone")
            case .recentNotes:
                return ("[PHONE-TEST] Недавняя выдуманная заметка: у зелёной калитки семь ступеней.", "MCP · тест iPhone")
            case .documentOutline:
                return ("{\"version\":\"test\",\"headings\":[{\"id\":\"b1\",\"title\":\"## Тестовая глава\",\"depth\":2,\"bytes\":120}],\"total\":1}", "MCP · тест iPhone")
            case .documentSection:
                return ("{\"version\":\"test\",\"sections\":[{\"query\":\"b1\",\"read\":{\"status\":\"complete\",\"blocks\":[{\"id\":\"b1\",\"section\":\"Тестовая глава\",\"text\":\"[PHONE-TEST] Выдуманный раздел документа.\"}]}}]}", "MCP · тест iPhone")
            case .documentFind:
                return ("{\"version\":\"test\",\"blocks\":[{\"id\":\"b2\",\"section\":\"Тестовая глава\",\"text\":\"[PHONE-TEST] Выдуманная запись документа.\"}]}", "MCP · тест iPhone")
            case .documentOpenItems:
                return ("{\"version\":\"test\",\"items\":[{\"number\":1,\"id\":\"b3\",\"text\":\"[PHONE-TEST] **[D12]** Тестовое дело.\"}],\"total\":1}", "MCP · тест iPhone")
            }
        }

        switch job {
        case .probe(let request): return try probe(request)
        case .createNote(let request):
            // Without the shared container the note would land where the app never looks.
            guard FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: SharedUserDefaults.defaultSuiteName) != nil
            else { throw CocoaError(.fileWriteNoPermission) }
            return try create(request)
        case .searchNotes(let args):
            let hits = try VoiceNoteSearch.search(args)
            let (text, count) = try encodeFragments(hits)
            return (text, "MCP · найдено \(count)")
        case .recentNotes(let args):
            let hits = try VoiceNoteSearch.recent(args)
            let (text, count) = try encodeFragments(hits)
            return (text, "MCP · недавних \(count)")
        case .getNote(let args):
            guard let detail = try VoiceNoteSearch.note(args) else {
                return ("Заметка не найдена.", "MCP · заметка не найдена")
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let text = String(decoding: try encoder.encode(detail), as: UTF8.self)
            return (text, "MCP · заметка")
        case .documentOutline(let args):
            let outcome = try VoiceDocumentSearch.outline(args)
            return (outcome.text, outcome.available ? "MCP · оглавление документа" : "MCP · нет копии документа")
        case .documentSection(let args):
            let outcome = try VoiceDocumentSearch.section(args)
            return (outcome.text, outcome.available ? "MCP · раздел документа" : "MCP · нет копии документа")
        case .documentFind(let args):
            let outcome = try VoiceDocumentSearch.find(args)
            return (outcome.text, outcome.available ? "MCP · поиск по документу: \(outcome.count)" : "MCP · нет копии документа")
        case .documentOpenItems(let args):
            let outcome = try VoiceDocumentSearch.openItems(args)
            return (outcome.text, outcome.available ? "MCP · открытые дела: \(outcome.count)" : "MCP · нет копии документа")
        }
    }

    private static func encodeFragments(_ hits: [VoiceNoteSearch.Fragment]) throws -> (text: String, count: Int) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var trimmed = hits
        var data = try encoder.encode(trimmed)
        while data.count > 23_500 && trimmed.count > 1 {
            trimmed.removeLast()
            data = try encoder.encode(trimmed)
        }
        return (String(decoding: data, as: UTF8.self), trimmed.count)
    }
}
