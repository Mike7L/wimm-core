import Foundation
import notify
import WimmDomain
import WimmInfrastructure

/// Carries out the trash requests an agent leaves at the user's word
/// (`wimm notes trash --apply`; contract in `NoteTrashRequests`). Studio is
/// the one writer of the sync ledger and the only process that reaches
/// iCloud, so the move and the tombstone are its own delete, the same as the
/// note panel's (`NoteTrash`). Looks at the queue when the CLI posts its wake
/// (Darwin notify), shortly after launch, and every few minutes (a request
/// carried here from a mirror by the sync job). One run at a time, off the
/// main actor; light mode too.
@MainActor
final class StudioTrashRequests {
    static let fallbackInterval: TimeInterval = 5 * 60
    static let launchDelay: TimeInterval = 10

    private let onTrashed: @MainActor () -> Void
    private var notifyToken: Int32 = 0
    private var registered = false
    private var timer: Timer?
    private var running = false
    private var again = false

    init(onTrashed: @escaping @MainActor () -> Void) {
        self.onTrashed = onTrashed
    }

    func start() {
        guard !registered else { return }
        registered = true
        let status = notify_register_dispatch(NoteTrashRequests.wakeName, &notifyToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        if status != 0 {  // NOTIFY_STATUS_OK
            log("[TrashRequest] wake registration failed: \(status); checking on the timer only")
        }
        timer = Timer.scheduledTimer(withTimeInterval: Self.fallbackInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchDelay) { [weak self] in
            self?.check()
        }
    }

    func stop() {
        if registered { notify_cancel(notifyToken) }
        registered = false
        timer?.invalidate()
        timer = nil
    }

    func check() {
        guard !running else {
            again = true
            return
        }
        running = true
        Task { @MainActor [weak self] in
            let receipts = await Task.detached(priority: .utility) {
                await NoteTrashRequests.runPending(trash: { url in
                    await NoteTrash.moveToTrashReporting(url, cloudSync: .live())
                })
            }.value
            guard let self else { return }
            self.running = false
            if receipts.contains(where: { $0.notes.contains { $0.result == "trashed" } }) {
                // The files left the library: only a full pass drops their entries.
                self.onTrashed()
            }
            if self.again {
                self.again = false
                self.check()
            }
        }
    }
}
