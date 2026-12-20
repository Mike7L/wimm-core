import Foundation
import UserNotifications
import WimmInfrastructure
import WimmSecretary

final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var completion: ((String) -> Void)?
    private var worker: Task<Void, Never>?
    /// What to show if time runs out during the upload: the save is already done.
    private var staged: String?

    private enum RelayJob: Decodable {
        case probe(VoiceTaskProbe.Request)
        case searchNotes(VoiceNoteSearch.Request)
        case recentNotes(VoiceNoteSearch.RecentRequest)
        case getNote(VoiceNoteSearch.NoteRequest)
        case createNote(VoiceNoteCreate.Request)
        case createTaskDraft(text: String, client: String?)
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
            case "create_task_draft":
                // `client` is the relay's word for the OAuth client, never the model's.
                let args = try container.decode([String: String].self, forKey: .arguments)
                guard let text = args["text"], Set(args.keys).isSubset(of: ["text", "client"])
                else { throw CocoaError(.coderInvalidValue) }
                self = .createTaskDraft(text: text, client: args["client"])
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

    /// What a write tells the owner when it fails or its reply is lost.
    private enum Writing {
        case nothing
        case note
        case draft

        var failed: String? {
            switch self {
            case .nothing: return nil
            case .note: return "MCP · заметка не сохранена"
            case .draft: return "MCP · черновик поручения не сохранён"
            }
        }

        var unconfirmed: String? {
            switch self {
            case .nothing: return nil
            case .note: return "MCP · заметка сохранена, подтверждение не дошло"
            case .draft: return "MCP · черновик сохранён, подтверждение не дошло"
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
        let started = Date()
        lock.withLock {
            staged = nil
            completion = { message in
                banner.body = message
                handler(banner)
            }
            worker = Task {
                let message = await Self.process(id, started: started) { saved in
                    self.lock.withLock { self.staged = saved }
                }
                self.finish(message)
            }
        }
    }

    override func serviceExtensionTimeWillExpire() {
        finish(lock.withLock { staged } ?? "MCP · время истекло")
    }

    private func finish(_ message: String) {
        let deliver = lock.withLock {
            let callback = completion
            completion = nil
            worker?.cancel()
            worker = nil
            return callback
        }
        deliver?(PrivateMode.isEnabled ? "MCP · приватный режим" : message)
    }

    /// The longest the upload of a saved note may hold the banner back, and
    /// the latest second of the extension's life it may still run in.
    private static let uploadWait: TimeInterval = 8
    private static let uploadEnd: TimeInterval = 24

    /// `stage` is told the banner of a finished save before its upload starts.
    private static func process(_ id: String, started: Date,
                                stage: @escaping @Sendable (String) -> Void) async -> String {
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
        var writing = Writing.nothing
        do {
            let data = try await transfer()
            let job = try JSONDecoder().decode(RelayJob.self, from: data)
            guard PhoneRelay.current() == relay else { throw CancellationError() }
            switch job {
            case .createNote:
                writing = .note
                guard PhoneRelay.canCreate else {
                    _ = try? await transfer(["error": "create_disabled"])
                    return "MCP · сохранение заметок выключено"
                }
            // Its switch is read under the save's lock (`DraftDisabled` below).
            case .createTaskDraft: writing = .draft
            default: break
            }
            var upload: (id: String, sent: String)?
            let (text, status) = try execute(job, fixture: relay.fixture) { upload = ($0, $1) }
            var banner = status
            var confirmed = true
            do {
                _ = try await transfer(["text": text])
            } catch {
                // The note is on disk; only the confirmation was lost.
                guard let lost = writing.unconfirmed, !PrivateMode.isEnabled else { throw error }
                banner = lost
                confirmed = false
            }
            // A note saved to the library goes to iCloud now, after the reply:
            // the assistant never waits for it. Read tools and test notes
            // start no CloudKit. On a failure the hand-off stays for the app.
            if let upload, !PrivateMode.isEnabled {
                stage(banner)
                let left = min(uploadWait, uploadEnd - Date().timeIntervalSince(started))
                if left >= 2 {
                    let sent = await VoiceNoteCreate.upload(id: upload.id, transport: CloudKitRecordingSyncTransport(),
                                                            within: left)
                    if sent, confirmed { banner = upload.sent }
                }
            }
            // The preview may include note text; do not show it if access
            // was revoked while the relay reply was in flight.
            if PrivateMode.isEnabled { return "MCP · приватный режим" }
            guard confirmed else { return banner }
            guard PhoneRelay.current() == relay else { return "MCP · поиск выключен" }
            return banner
        } catch {
            if PrivateMode.isEnabled || PrivateMode.isRefusal(error) { return "MCP · приватный режим" }
            if error is VoiceNoteCreate.DraftDisabled {
                _ = try? await transfer(["error": "create_disabled"])
                return "MCP · черновики поручений выключены"
            }
            if let banner = writing.failed {
                _ = try? await transfer(["error": "save_failed"])
                return banner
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

    /// `saved` is told the id of a note written to the library and the banner
    /// to show once it has reached iCloud.
    private static func execute(_ job: RelayJob, fixture: Bool,
                                saved: (_ id: String, _ sent: String) -> Void) throws -> (text: String, status: String) {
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
            if test == nil {
                saved(receipt.id, (receipt.repeated ? "MCP · заметка уже сохранена, отправлена в iCloud: "
                                                    : "MCP · заметка сохранена и отправлена в iCloud: ") + title)
            }
            // In the library this banner stays only when the note did not reach iCloud.
            let kept = (receipt.repeated ? "MCP · заметка уже сохранена" : "MCP · сохранена заметка")
                + (test == nil ? " · откройте Wimm: " : ": ")
            return (String(decoding: try encoder.encode(receipt), as: UTF8.self), kept + title)
        }
        /// Without a test place the draft goes to the library; `process` then sends it to iCloud.
        func draft(_ text: String, client: String?, test: (notes: URL, receipts: URL)? = nil) throws -> (String, String) {
            let allowed = { PhoneRelay.canDraftTasks }
            let reply = try test.map {
                try VoiceNoteCreate.saveTaskDraft(text: text, client: client, allowed: allowed,
                                                  directory: $0.notes, receipts: $0.receipts,
                                                  isPrivate: { PrivateMode.isEnabled })
            } ?? VoiceNoteCreate.saveTaskDraft(text: text, client: client, allowed: allowed)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let kept = reply.repeated ? "уже сохранён" : "сохранён"
            func preview(_ delivery: String) -> String {
                VoiceRelayNotificationPreview.make(action: "Черновик поручения",
                                                   outcome: kept + ", не запущен · " + delivery, snippets: [text])
            }
            if test == nil { saved(reply.id, preview("отправлен в iCloud")) }
            return (String(decoding: try encoder.encode(reply), as: UTF8.self),
                    preview(test == nil ? "откройте Wimm" : "тест, вне библиотеки"))
        }
        /// Without the shared container a note would land where the app never looks.
        func requireLibrary() throws {
            guard FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: SharedUserDefaults.defaultSuiteName) != nil
            else { throw CocoaError(.fileWriteNoPermission) }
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
            case .createTaskDraft(let text, let client):
                return try draft(text, client: client, test: (notes, receipts))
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
            try requireLibrary()
            return try create(request)
        case .createTaskDraft(let text, let client):
            try requireLibrary()
            return try draft(text, client: client)
        case .searchNotes(let args):
            let hits = try VoiceNoteSearch.search(args)
            return try noteList(
                hits, action: "Поиск заметок",
                request: [args.query, dateRange(since: args.since, until: args.until)].compactMap { $0 }.joined(separator: " · ")
            )
        case .recentNotes(let args):
            let hits = try VoiceNoteSearch.recent(args)
            return try noteList(
                hits, action: "Свежие заметки",
                request: dateRange(since: args.since, until: args.until, days: args.days)
            )
        case .getNote(let args):
            guard let detail = try VoiceNoteSearch.note(args) else {
                return ("Заметка не найдена.", VoiceRelayNotificationPreview.make(
                    action: "Чтение заметки", request: args.id, outcome: "заметка не найдена"
                ))
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let text = String(decoding: try encoder.encode(detail), as: UTF8.self)
            return (text, VoiceRelayNotificationPreview.make(
                action: "Чтение заметки", request: args.id, outcome: "текст заметки",
                snippets: [detail.text]
            ))
        case .documentOutline(let args):
            let outcome = try VoiceDocumentSearch.outline(args)
            return documentResult(outcome, action: "Оглавление документа", summary: "разделов")
        case .documentSection(let args):
            let outcome = try VoiceDocumentSearch.section(args)
            return documentResult(outcome, action: "Чтение разделов",
                                  request: args.sections.joined(separator: ", "), summary: "фрагментов")
        case .documentFind(let args):
            let outcome = try VoiceDocumentSearch.find(args)
            return documentResult(outcome, action: "Поиск по документу",
                                  request: args.queries.joined(separator: ", "), summary: "фрагментов")
        case .documentOpenItems(let args):
            let outcome = try VoiceDocumentSearch.openItems(args)
            return documentResult(outcome, action: "Открытые дела", summary: "дел в ответе")
        }
    }

    private static func dateRange(since: String?, until: String?, days: Int? = nil) -> String? {
        var parts: [String] = []
        if let since { parts.append("с \(since.prefix(10))") }
        else if let days { parts.append("дней: \(min(365, max(1, days)))") }
        if let until { parts.append("до \(until.prefix(10))") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    private static func noteList(
        _ hits: [VoiceNoteSearch.Fragment], action: String, request: String?
    ) throws -> (text: String, status: String) {
        let (text, count) = try encodeFragments(hits)
        return (text, VoiceRelayNotificationPreview.make(
            action: action, request: request,
            outcome: count == 0 ? "ничего не найдено" : "заметок: \(count)",
            snippets: Array(hits.prefix(min(2, count)).map(\.text))
        ))
    }

    private static func documentResult(
        _ outcome: VoiceDocumentSearch.Outcome, action: String, request: String? = nil, summary: String
    ) -> (text: String, status: String) {
        let summaryText = outcome.available ? "\(summary): \(outcome.count)" : "нет копии документа на iPhone"
        return (outcome.text, VoiceRelayNotificationPreview.make(
            action: action, request: request, outcome: summaryText,
            snippets: outcome.available ? VoiceRelayNotificationPreview.documentSnippets(outcome.text) : []
        ))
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
