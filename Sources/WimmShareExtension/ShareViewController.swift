import UIKit
import UniformTypeIdentifiers
import WimmDomain
import WimmInfrastructure

/// Receives content shared from other apps (Voice Memos, Photos, Files,
/// Safari, notes apps …), drops it into the App Group inbox, turns it into a
/// note there (`ShareInboxImport`, through the Rust core) and sends that note
/// to iCloud at once (`ShareUploadHandoff`), so the Mac has it within seconds —
/// the app may not be opened for hours. Whatever does not get that far stays in the inbox or
/// the handoff, and the app finishes it (`AppState.drainShareInbox`,
/// `sync/handoff.rs`).
final class ShareViewController: UIViewController {
    /// The inbox path is `ShareInboxImport.inboxDirectory()`; spelled out here
    /// too because the files are staged beside it.
    private static let appGroupID = "group.com.wimm.app"

    /// How long the sheet waits for iCloud before it closes; the upload goes
    /// on in the background (`performExpiringActivity`) after that.
    private static let uploadWaitSeconds: TimeInterval = 10

    /// Mirrors FileStore.supportedAudioExtensions + supportedDocumentExtensions;
    /// anything else is dropped by the drain anyway, so refuse it here where we
    /// can still tell the user that nothing was imported.
    private static let supportedExtensions: Set<String> = [
        // audio
        "m4a", "mp3", "wav", "aiff", "aif", "caf", "flac", "aac", "opus", "oga", "ogg",
        // documents
        "pdf", "png", "jpg", "jpeg", "heic", "gif", "webp",
        "txt", "md", "markdown", "log", "csv", "text", "docx", "doc",
    ]

    /// Types we can pull a file representation for, in preference order. The
    /// office identifiers have no UTType constant, so they are spelled out.
    private static let fileTypeIdentifiers: [String] = [
        UTType.audio.identifier,
        UTType.image.identifier,
        UTType.pdf.identifier,
        "org.openxmlformats.wordprocessingml.document",
        "com.microsoft.word.doc",
        UTType.text.identifier,
    ]

    private static var inboxDirectory: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent("Wimm/ShareInbox", isDirectory: true)
    }

    private let iconView = UIImageView()
    private let statusLabel = UILabel()
    private let detailLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var didStart = false
    private var didComplete = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        iconView.contentMode = .scaleAspectFit
        iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 64, weight: .semibold)
        iconView.isHidden = true

        statusLabel.text = ShareText.importing
        statusLabel.font = .preferredFont(forTextStyle: .title2)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = .secondaryLabel
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0
        detailLabel.isHidden = true

        let stack = UIStackView(arrangedSubviews: [spinner, iconView, statusLabel, detailLabel])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.setCustomSpacing(20, after: iconView)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
        ])
        spinner.startAnimating()

        // A tap closes the confirmation early.
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(closeTapped)))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didStart else { return }
        didStart = true
        processAttachments()
    }

    private func processAttachments() {
        guard let inbox = Self.inboxDirectory else {
            finish(importedCount: 0)
            return
        }
        // Stage into a sibling tmp dir, then rename into the inbox so the
        // main app never sees half-copied files.
        let staging = inbox.deletingLastPathComponent()
            .appendingPathComponent("ShareInboxTmp", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)

        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        let attachments: [(provider: NSItemProvider, item: NSExtensionItem)] = items.flatMap { item in
            (item.attachments ?? []).map { ($0, item) }
        }
        guard !attachments.isEmpty else {
            finish(importedCount: 0)
            return
        }

        let group = DispatchGroup()
        let counter = ImportCounter()
        let sink = InboxSink(inbox: inbox, staging: staging)
        for (provider, item) in attachments {
            group.enter()
            Self.handle(provider: provider, item: item, sink: sink) { didImport in
                if didImport { counter.increment() }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            self?.importAndSend(sink.claimed, inboxCount: counter.value)
        }
    }

    /// Makes notes of what reached the inbox and sends them to iCloud. The
    /// sheet shows the result once every note is sent or after
    /// `uploadWaitSeconds`, whichever comes first.
    private func importAndSend(_ inboxFiles: [URL], inboxCount: Int) {
        guard !inboxFiles.isEmpty else {
            finish(importedCount: inboxCount)
            return
        }
        let run = ShareSendRun(files: inboxFiles, voiceMemosName: ShareText.voiceMemos)
        run.start()
        Task { @MainActor [weak self] in
            let sent = await run.wait(atMost: Self.uploadWaitSeconds)
            self?.finish(importedCount: inboxCount, sent: sent)
        }
    }

    /// Resolves one attachment into the inbox. Concrete media types win over
    /// the generic file/web URL fallbacks, so a shared photo lands as an image
    /// rather than as a link to it.
    private static func handle(
        provider: NSItemProvider,
        item: NSExtensionItem,
        sink: InboxSink,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        if let identifier = registeredIdentifier(of: provider, conformingTo: fileTypeIdentifiers) {
            let title = itemTitle(of: item)
            // Chat apps (WhatsApp, Telegram) share text as an in-memory string;
            // its "file representation" is a keyed-archived NSString, not text.
            // Load the item itself: a string becomes a text note, a file URL
            // (a shared .txt/.md file) is copied as before.
            if UTType(identifier)?.conforms(to: .text) == true {
                provider.loadItem(forTypeIdentifier: identifier) { value, _ in
                    completion(ingestText(value, identifier: identifier, title: title, sink: sink))
                }
                return
            }
            provider.loadFileRepresentation(forTypeIdentifier: identifier) { url, _ in
                guard let url else { completion(false); return }
                completion(sink.ingest(fileAt: url, preferredType: identifier, title: title))
            }
            return
        }

        // Registered only as a file URL (exotic audio formats, files whose UTI
        // we don't enumerate): accept it if the extension is importable.
        if let identifier = registeredIdentifier(of: provider, conformingTo: [UTType.fileURL.identifier]) {
            let title = itemTitle(of: item)
            provider.loadItem(forTypeIdentifier: identifier) { value, _ in
                guard let url = value as? URL else { completion(false); return }
                completion(sink.ingest(fileAt: url, preferredType: nil, title: title))
            }
            return
        }

        // Web links (Safari, mail, chat apps) become a small text note.
        if let identifier = registeredIdentifier(of: provider, conformingTo: [UTType.url.identifier]) {
            let title = itemTitle(of: item)
            provider.loadItem(forTypeIdentifier: identifier) { value, _ in
                guard let url = value as? URL else { completion(false); return }
                let body = [title, url.absoluteString].compactMap { $0 }.joined(separator: "\n")
                completion(sink.ingest(
                    text: body,
                    fileName: title ?? url.host ?? "Link",
                    provenance: ShareProvenance(link: url, title: title)
                ))
            }
            return
        }

        completion(false)
    }

    private static func ingestText(
        _ value: NSSecureCoding?,
        identifier: String,
        title: String?,
        sink: InboxSink
    ) -> Bool {
        let text: String?
        switch value {
        case let url as URL where url.isFileURL:
            return sink.ingest(fileAt: url, preferredType: identifier, title: title)
        case let string as String:
            text = string
        case let attributed as NSAttributedString:
            text = attributed.string
        case let data as Data:
            text = SharedText.decode(data)
        default:
            text = nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return sink.ingest(text: text, fileName: title ?? "Text", provenance: ShareProvenance(text: title))
    }

    /// `loadItem`/`loadFileRepresentation` want an identifier the provider
    /// actually registered, so map our conformance list onto its own list
    /// (a shared .md file registers `net.daringfireball.markdown`, not `public.text`).
    private static func registeredIdentifier(
        of provider: NSItemProvider,
        conformingTo candidates: [String]
    ) -> String? {
        for candidate in candidates {
            guard let type = UTType(candidate) else { continue }
            let match = provider.registeredTypeIdentifiers.first { registered in
                registered == candidate || UTType(registered)?.conforms(to: type) == true
            }
            if let match { return match }
        }
        return nil
    }

    /// Page title for a shared link. Several apps put the bare URL into
    /// `attributedContentText`, which would only duplicate the link — skip it.
    private static func itemTitle(of item: NSExtensionItem) -> String? {
        let raw = item.attributedTitle?.string ?? item.attributedContentText?.string
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !trimmed.lowercased().hasPrefix("http")
        else {
            return nil
        }
        return trimmed
    }

    static func isSupported(extension ext: String) -> Bool {
        supportedExtensions.contains(ext.lowercased())
    }

    /// Shows a clear result before the sheet goes away: a check mark with the
    /// count when something reached the inbox, otherwise why nothing did.
    private func finish(importedCount: Int, sent: Bool = false) {
        spinner.stopAnimating()
        spinner.isHidden = true
        let saved = importedCount > 0
        iconView.image = UIImage(systemName: saved ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        iconView.tintColor = saved ? .systemGreen : .systemOrange
        iconView.isHidden = false
        statusLabel.text = saved ? ShareText.saved : ShareText.nothingSaved
        detailLabel.text = saved
            ? (sent ? ShareText.sentDetail : ShareText.savedDetail(count: importedCount))
            : ShareText.nothingSavedDetail
        detailLabel.isHidden = false

        iconView.transform = CGAffineTransform(scaleX: 0.5, y: 0.5)
        iconView.alpha = 0
        UIView.animate(
            withDuration: 0.35, delay: 0,
            usingSpringWithDamping: 0.55, initialSpringVelocity: 0.8
        ) {
            self.iconView.transform = .identity
            self.iconView.alpha = 1
        }
        UINotificationFeedbackGenerator().notificationOccurred(saved ? .success : .warning)

        DispatchQueue.main.asyncAfter(deadline: .now() + (saved ? 1.4 : 2.5)) { [weak self] in
            self?.complete()
        }
    }

    @objc private func closeTapped() {
        // Only once the result is on screen; never cut an import short.
        guard !iconView.isHidden else { return }
        complete()
    }

    private func complete() {
        guard !didComplete else { return }
        didComplete = true
        extensionContext?.completeRequest(returningItems: nil)
    }
}

/// The sheet's texts, from the extension's own `Resources/<language>.lproj`
/// (en, ru, de). The extension links the shared packages but not the app, so
/// these are not the app's `L10n` strings; keep the wording in step by hand.
private enum ShareText {
    static var importing: String {
        NSLocalizedString("share.saving", comment: "Share sheet: the item is being saved")
    }
    static var saved: String {
        NSLocalizedString("share.saved", comment: "Share sheet: the item reached the inbox")
    }
    static var nothingSaved: String {
        NSLocalizedString("share.nothing_saved", comment: "Share sheet: nothing reached the inbox")
    }
    static var sentDetail: String {
        NSLocalizedString("share.saved.detail.sent", comment: "Share sheet: the note is already in iCloud")
    }
    static var voiceMemos: String {
        NSLocalizedString("share.source.voice_memos", comment: "Apple's Voice Memos app as a note source")
    }
    static var nothingSavedDetail: String {
        NSLocalizedString("share.nothing_saved.detail", comment: "Share sheet: why nothing was saved")
    }

    /// One note is named without a number; the plural forms for more are in
    /// `Localizable.stringsdict`.
    static func savedDetail(count: Int) -> String {
        if count == 1 {
            return NSLocalizedString("share.saved.detail.one", comment: "Share sheet: one note saved")
        }
        return String.localizedStringWithFormat(
            NSLocalizedString("share.saved.detail.count", comment: "Share sheet: several notes saved"),
            count
        )
    }
}

/// Writes resolved attachments into the App Group inbox. Load handlers run on
/// background queues, so every entry point is thread-safe, and the provider's
/// temp file is consumed before the handler returns.
private final class InboxSink: @unchecked Sendable {
    private let inbox: URL
    private let staging: URL
    private let lock = NSLock()
    private var claimedFiles: [URL] = []

    /// Inbox files this sheet wrote, in the order they arrived.
    var claimed: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return claimedFiles
    }

    init(inbox: URL, staging: URL) {
        self.inbox = inbox
        self.staging = staging
    }

    func ingest(fileAt url: URL, preferredType: String?, title: String?) -> Bool {
        guard let fileName = Self.normalizedFileName(for: url, preferredType: preferredType) else {
            return false
        }
        let staged = staging.appendingPathComponent(UUID().uuidString + "-" + fileName)
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        // Read the dates before copying: the copy gets fresh ones.
        let provenance = ShareProvenance(file: url, title: title)
        do {
            try FileManager.default.copyItem(at: url, to: staged)
            try move(staged: staged, fileName: fileName, provenance: provenance)
            return true
        } catch {
            try? FileManager.default.removeItem(at: staged)
            return false
        }
    }

    func ingest(text: String, fileName: String, provenance: ShareProvenance) -> Bool {
        let named = Self.sanitize(fileName) + ".txt"
        let staged = staging.appendingPathComponent(UUID().uuidString + "-" + named)
        do {
            try Data(text.utf8).write(to: staged, options: .atomic)
            try move(staged: staged, fileName: named, provenance: provenance)
            return true
        } catch {
            try? FileManager.default.removeItem(at: staged)
            return false
        }
    }

    /// The provenance sidecar lands in the inbox before its file, so the
    /// drain never sees a file whose sidecar is still on the way. It is
    /// best-effort: a note without one is still a note.
    private func move(staged: URL, fileName: String, provenance: ShareProvenance) throws {
        lock.lock()
        defer { lock.unlock() }
        let destination = uniqueDestination(for: fileName)
        if let data = try? JSONSerialization.data(withJSONObject: provenance.json) {
            let stagedSidecar = staging.appendingPathComponent(UUID().uuidString + ".share.json")
            let sidecar = destination.appendingPathExtension("share.json")
            if (try? data.write(to: stagedSidecar, options: .atomic)) != nil {
                try? FileManager.default.moveItem(at: stagedSidecar, to: sidecar)
            }
        }
        try FileManager.default.moveItem(at: staged, to: destination)
        claimedFiles.append(destination)
    }

    /// Keeps the original name (it becomes the note title) but forces an
    /// extension the import pipeline understands, falling back to the UTI's
    /// preferred one when the provider handed us a bare temp file.
    private static func normalizedFileName(for url: URL, preferredType: String?) -> String? {
        let base = sanitize(url.deletingPathExtension().lastPathComponent)
        let ext = url.pathExtension.lowercased()
        if ShareViewController.isSupported(extension: ext) {
            return base + "." + ext
        }
        guard
            let preferredType,
            let fallback = UTType(preferredType)?.preferredFilenameExtension?.lowercased(),
            ShareViewController.isSupported(extension: fallback)
        else {
            return nil
        }
        return base + "." + fallback
    }

    private static func sanitize(_ name: String) -> String {
        let cleaned = name
            .components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r\t"))
            .joined(separator: " ")
        let trimmed = String(cleaned.prefix(60)).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Shared" : trimmed
    }

    private func uniqueDestination(for fileName: String) -> URL {
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var candidate = inbox.appendingPathComponent(fileName)
        var attempt = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = inbox.appendingPathComponent("\(base)-\(attempt).\(ext)")
            attempt += 1
        }
        return candidate
    }
}

/// What the extension knows about a shared item before it is copied away:
/// the original name, the link, and the file's own dates. Written as
/// `<inbox file>.share.json`; Rust reads it (keep the keys in sync with
/// `share_import.rs`). iOS gives an extension no public way to learn which app
/// shared the item, so there is no app field — the import infers one from the
/// file's embedded metadata instead.
private struct ShareProvenance {
    var json: [String: Any] = [:]

    init(file url: URL, title: String?) {
        json["fileName"] = url.lastPathComponent
        if let title { json["title"] = title }
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        if let created = values?.creationDate { json["fileCreated"] = Self.iso(created) }
        if let modified = values?.contentModificationDate { json["fileModified"] = Self.iso(modified) }
        json["sharedAt"] = Self.iso(Date())
    }

    init(link: URL, title: String?) {
        json["url"] = link.absoluteString
        if let title { json["title"] = title }
        json["sharedAt"] = Self.iso(Date())
    }

    init(text title: String?) {
        if let title { json["title"] = title }
        json["sharedAt"] = Self.iso(Date())
    }

    private static func iso(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}

/// Text that arrived as bytes: plain UTF-8/UTF-16, or a keyed-archived
/// NSString/NSAttributedString (what iOS writes for an in-memory string).
/// Duplicated in `ShareInboxImport.repairArchivedText` for older inbox files.
enum SharedText {
    static func decode(_ data: Data) -> String? {
        if data.starts(with: Array("bplist00".utf8)) {
            let classes: [AnyClass] = [NSString.self, NSAttributedString.self]
            let object = try? NSKeyedUnarchiver.unarchivedObject(ofClasses: classes, from: data)
            if let string = object as? String { return string }
            if let attributed = object as? NSAttributedString { return attributed.string }
            return nil
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
    }
}

/// Load handlers run on background queues; serialize the count.
private final class ImportCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// One sheet's import and upload, run off the main thread. It keeps going
/// after the sheet closes: iOS gives an extension some background time for
/// it (`performExpiringActivity`); if that runs out first, the inbox file or
/// the handoff is still there and the app finishes the job.
private final class ShareSendRun: @unchecked Sendable {
    private let files: [URL]
    private let voiceMemosName: String
    private let lock = NSLock()
    private var done = false
    private var allSent = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(files: [URL], voiceMemosName: String) {
        self.files = files
        self.voiceMemosName = voiceMemosName
    }

    func start() {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending a shared note to iCloud") { [self] expired in
            // Called a second time with `expired` when the time is up: the
            // work then simply stops where it is.
            guard !expired else { return }
            let semaphore = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) { [self] in
                await self.work()
                semaphore.signal()
            }
            semaphore.wait()
        }
    }

    private func work() async {
        // Before the first note is made: its place is written through this one.
        RustCore.current = .shared
        let cloud = CloudKitSyncCloud()
        var sentAll = true
        for file in files {
            do {
                // The simulator has no Rust core.
                guard let core = RustCore.shared else { throw NoteReadError(code: "no_core") }
                let outcome = try await ShareInboxImport.importFile(at: file, into: core, voiceMemosName: voiceMemosName)
                guard case .imported(let note) = outcome else { continue }
                if !(await ShareUploadHandoff.upload(note, core: core, cloud: cloud)) {
                    sentAll = false
                }
            } catch {
                // Stays in the inbox; the app imports it on its next foreground.
                log("[ShareInbox] import in the extension failed for \(file.lastPathComponent): \(error)")
                sentAll = false
            }
        }
        lock.lock()
        done = true
        allSent = sentAll
        let waiting = waiters.values
        waiters = [:]
        lock.unlock()
        waiting.forEach { $0.resume() }
    }

    /// Whether every note reached iCloud within `seconds`.
    func wait(atMost seconds: TimeInterval) async -> Bool {
        let id = UUID()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if done {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters[id] = continuation
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
                lock.lock()
                let waiting = waiters.removeValue(forKey: id)
                lock.unlock()
                waiting?.resume()
            }
        }
        lock.lock()
        defer { lock.unlock() }
        return done && allSent
    }
}
