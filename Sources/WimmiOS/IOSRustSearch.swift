#if os(iOS)
import UIKit
import WimmDomain
import WimmInfrastructure

/// What Алёна reads on this phone, through the linked Rust core.
enum IOSRustSearch {
    static let notes: AlenaNotes? = RustCore.shared.map { core in
        // Shorter than Studio's 15 minutes: the note texts stay in memory until then.
        let notes = AlenaNotes(core: core, idleSeconds: 5 * 60)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in Task.detached(priority: .utility) { notes.evict() } }
        return notes
    }

    /// One question's reader. Reads this phone's copies of the document and of the
    /// secretary's questions, so not for the main thread; the notes only when asked.
    static func reader() throws -> AlenaReader {
        notes?.used()
        return try AlenaReader(core: RustCore.shared, surface: .phone, document: .text(IOSDocumentCopy.load()?.text ?? ""),
                               queue: IOSDocumentCopy.queue().map { .text($0) }, search: false)
    }
}
#endif
