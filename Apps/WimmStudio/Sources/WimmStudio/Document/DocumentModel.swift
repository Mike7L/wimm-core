import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers
import WimmDocumentUI
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The personal document, its comment threads and block editing — the same
/// files and the same rules as the main app's Personal document window
/// (coordinated save that refuses to overwrite an outside change, threads in
/// `secretary/threads.jsonl` beside the Markdown), with a new UI on top.
@MainActor @Observable
final class DocumentModel {
    private(set) var document: PersonalDocument?
    private(set) var fileURL: URL?
    private(set) var threads: [DocumentCommentThread] = []
    private(set) var threadsByBlock: [Int: [DocumentCommentThread]] = [:]
    private(set) var detached: [DocumentCommentThread] = []
    var errorMessage: String?
    var isEditing = false
    @ObservationIgnored var onNoteCreated: (@MainActor (URL) -> Void)?

    let secretary = PersonalDocumentSecretary()
    private(set) var hasSecretaryWorkspace = false

    func runSecretary(_ kind: SecretaryRunKind) {
        guard let fileURL, !secretary.isRunning, !isEditing else { return }
        secretary.core = StudioNoteWriter.core
        secretary.start(kind, document: fileURL) { [weak self] in await self?.load() }
    }

    @ObservationIgnored private var comments: DocumentCommentStore?
    @ObservationIgnored private var commentsModified: Date?
    /// Counts the readings of the comments: only the latest one is shown.
    @ObservationIgnored private var commentsReading = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var scoped: URL?
    private static let bookmarkKey = "WimmStudio.documentBookmark"

    init(url: URL? = nil) {
        if let url {
            open(url, remember: false)
            return
        }
        // Never auto-discover a real personal document from a test process.
        guard !StoragePaths.isTestProcess else { return }
        if let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) {
                open(url, remember: stale)
                return
            }
        }
        let conventional = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Projects/_ME/docs/me_structured.md")
        if FileManager.default.fileExists(atPath: conventional.path) { open(conventional, remember: false) }
    }

    var commentsFileURL: URL? { comments?.fileURL }

    func choose() {
        guard !secretary.isRunning, !isEditing else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.directoryURL = fileURL?.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url, remember: true)
        Task { await load() }
    }

    private func open(_ url: URL, remember: Bool) {
        scoped?.stopAccessingSecurityScopedResource()
        scoped = url.startAccessingSecurityScopedResource() ? url : nil
        fileURL = url
        comments = nil
        commentsModified = nil
        commentsReading += 1
        document = nil
        threads = []; threadsByBlock = [:]; detached = []
        if remember, let data = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        }
        locateWorkspace()
    }

    /// Asked again with every load: the folder of a secretary can appear later.
    private func locateWorkspace() {
        guard let fileURL else { return }
        do {
            comments = try DocumentCommentStore(document: fileURL)
            hasSecretaryWorkspace = try SecretaryWorkspace(document: fileURL) != nil
        } catch {
            hasSecretaryWorkspace = false
            errorMessage = error.localizedDescription
        }
    }

    /// One after the other: an older reading that ends last would bring its text back.
    func load() async {
        let before = loading
        let task = Task {
            await before?.value
            await read()
        }
        loading = task
        await task.value
    }

    private func read() async {
        guard !isEditing, let fileURL else { return }
        do {
            let loaded = try await PersonalDocument(file: fileURL)
            // An edit begun meanwhile belongs to the paragraphs that are shown.
            guard !isEditing, self.fileURL == fileURL else { return }
            document = loaded
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
        locateWorkspace()
        await reloadComments(force: true)
    }

    /// The document for a reader that must not depend on the document window (Алёна): the
    /// loaded text, else the file as it is on disk. Nothing is kept here, so a Studio whose
    /// document window was never opened holds the text only while an exchange reads it.
    func textForReading() -> String {
        if let document { return document.text }
        guard let fileURL else { return "" }
        return (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
    }

    // MARK: - Editing

    /// Replaces one block's Markdown. The save compares the file with what was
    /// loaded inside a coordinated write; an outside change is never overwritten.
    func replace(_ block: PersonalDocument.Block, with markdown: String) async -> Bool {
        guard !secretary.isRunning else { errorMessage = "The secretary is editing this document."; return false }
        guard let fileURL, let document else { return false }
        // By bytes: `==` calls two spellings of one letter equal.
        guard !markdown.utf8.elementsEqual(block.markdown.utf8) else { return true }
        let content = document.replacing(block, with: markdown)
        do {
            try await PersonalDocument.save(content, over: document, to: fileURL)
        } catch {
            errorMessage = (error as? CoreRefusal)?.isChangedOnDisk == true
                ? "The document changed on disk. Reload it before editing again."
                : error.localizedDescription
            return false
        }
        do {
            self.document = try await PersonalDocument(text: content)
            errorMessage = nil
            place()
        } catch { errorMessage = error.localizedDescription } // Saved, but the old text is shown until the next load.
        return true
    }

    // MARK: - Comments

    func target(for block: PersonalDocument.Block, _ quoted: QuotedText) async -> CommentTarget? {
        guard let fileURL, let document else { return nil }
        let section = document.section(of: block)
        do {
            return CommentTarget(documentURL: fileURL, section: section?.id, heading: section?.heading, selector: try await quoted.selector())
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// A reaction (any emoji) and/or a typed comment on a selection.
    func add(_ target: CommentTarget, text: String?, reaction: String?) async {
        let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !(text ?? "").isEmpty || reaction != nil else { return }
        await write { try await $0.add(on: target, text: (text ?? "").isEmpty ? nil : text, reaction: reaction) }
    }

    /// Creates a new library note (`.txt` + `.meta.json` in `Recordings/`) attached
    /// right after `block`, and registers it in `threads.jsonl` (`via: "note:..."`)
    /// so it is immediately visible under the paragraph, in the HUD, and on the timeline.
    @discardableResult
    func createNote(after block: PersonalDocument.Block, text: String, plainBlockText: String) async -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            guard let document, let fileURL else { return nil }
            let noteURL = try await DocumentNoteWriter.create(after: block, text: trimmed, plainBlockText: plainBlockText,
                                                               document: document, documentURL: fileURL)
            await reloadComments(force: true)
            onNoteCreated?(noteURL)
            return noteURL
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func reply(to thread: DocumentCommentThread, text: String) async {
        await write { try await $0.reply(to: thread.id, text: text, author: DocumentCommentAuthor.owner) }
    }

    func setStatus(_ status: DocumentCommentStatus, of thread: DocumentCommentThread) async {
        await write { try await $0.setStatus(status, of: thread.id, author: DocumentCommentAuthor.owner) }
    }

    private func write(_ change: (DocumentCommentStore) async throws -> Void) async {
        // Without the comments file its error is shown: the words are not dropped in silence.
        if comments == nil { locateWorkspace() }
        guard let comments else { return }
        do {
            try await change(comments)
            await reloadComments(force: true)
        } catch { errorMessage = error.localizedDescription }
    }

    /// Rereads the threads file when its date changed (the secretary and the
    /// voice path append from outside this model).
    func reloadComments(force: Bool = false) async {
        guard let comments else { return }
        // Read before the file: what is appended meanwhile makes the next look read again.
        let modified = (try? FileManager.default.attributesOfItem(atPath: comments.fileURL.path))?[.modificationDate] as? Date
        guard force || modified != commentsModified else { return }
        commentsReading += 1
        let reading = commentsReading
        do {
            let snapshot = try await comments.load()
            guard reading == commentsReading else { return }
            commentsModified = modified
            threads = snapshot.threads
            place()
        } catch { if reading == commentsReading { errorMessage = error.localizedDescription } }
    }

    private func place() {
        guard let document else { return }
        let threads = threads
        Task {
            do {
                let placement = try await document.place(threads)
                guard self.document?.sha256 == document.sha256, self.threads == threads else { return }
                threadsByBlock = Dictionary(grouping: threads.filter { placement[$0.id] != nil }) { placement[$0.id]! }
                detached = threads.filter { placement[$0.id] == nil }
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
