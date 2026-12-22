#if os(iOS)
import UIKit
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// Алёна's note reads through the linked Rust core. A simulator build has no
/// core: her note tools say the notes cannot be read, the document tools work.
enum IOSRustSearch {
    static let shared: RustStudioSearch? = {
        #if targetEnvironment(simulator)
        log("[Notes] rust_core missing")
        return nil
        #else
        // Shorter than Studio's 15 minutes: the note texts stay in memory until then.
        let search = RustStudioSearch(functions: .init(
            open: { wimm_core_open_v1($0) }, call: { wimm_core_call_v1($0, $1) },
            free: { wimm_core_free_v1($0) }, close: { wimm_core_close_v1($0) }), idleSeconds: 5 * 60)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
        ) { _ in Task { await search.evict() } }
        return search
        #endif
    }()

    /// One question's reader; its snapshot opens at the first read.
    static func reader(excluding source: URL) -> VikContextTools.Reader {
        shared?.reader(base: StoragePaths.baseDirectory(), excluding: source) ?? .unavailable
    }
}
#endif
