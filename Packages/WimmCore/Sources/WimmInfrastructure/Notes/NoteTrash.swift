import Foundation
import WimmDomain

/// A user's delete, the same on the Mac and on iOS: the note's files go to
/// `Trash/` (with the trash marker, `RecordingTrashSupport`), then its
/// tombstone is queued so the other devices drop it too. The local delete
/// never waits on iCloud: the tombstone sits in the sync ledger as
/// `pendingDelete` and later syncs retry it when offline. A delete that came
/// from another device uses `RecordingTrashSupport.moveToTrash` directly.
/// `async` so the file moves run off the caller's (main) actor.
public enum NoteTrash {
    @discardableResult
    public static func moveToTrash(_ file: URL, cloudSync: CloudRecordingSyncService?) async -> URL? {
        let trashed = RecordingTrashSupport.moveToTrash(file: file, onFailure: { source, error in
            log("Failed to move \(source.lastPathComponent) to trash: \(error)")
        })
        if let trashed, let cloudSync {
            Task.detached(priority: .utility) {
                do {
                    try await cloudSync.markTrashed(trashedURL: trashed, originalURL: file)
                } catch {
                    log("[CloudSync] could not queue delete of \(file.lastPathComponent): \(error)")
                }
            }
        }
        return trashed
    }

    /// The same delete, awaited: for a caller that reports what happened
    /// (`NoteTrashRequests`). `cloud` is nil without a sync engine; a ledger
    /// that could not record the tombstone is `.failed` (the note is in Trash).
    public enum CloudOutcome: String, Sendable {
        case sent, queued, local, failed
    }

    public static func moveToTrashReporting(
        _ file: URL, cloudSync: CloudRecordingSyncService?
    ) async -> (trashed: URL?, cloud: CloudOutcome?) {
        guard let trashed = RecordingTrashSupport.moveToTrash(file: file, onFailure: { source, error in
            log("Failed to move \(source.lastPathComponent) to trash: \(error)")
        }) else { return (nil, nil) }
        guard let cloudSync else { return (trashed, nil) }
        do {
            switch try await cloudSync.markTrashedReporting(trashedURL: trashed, originalURL: file) {
            case .sent: return (trashed, .sent)
            case .queued: return (trashed, .queued)
            case .noCloudRecord: return (trashed, .local)
            }
        } catch {
            log("[CloudSync] could not queue delete of \(file.lastPathComponent): \(error)")
            return (trashed, .failed)
        }
    }

    /// The user's restore: the note's files go back to Recordings (under the
    /// name the trash marker kept, `RecordingTrashSupport`), the marker is
    /// dropped, and the note is queued for upload again so devices that
    /// applied its tombstone get it back (`markRestored`).
    @discardableResult
    public static func restore(_ trashedFile: URL, cloudSync: CloudRecordingSyncService?) async -> URL? {
        let restored = RecordingTrashSupport.restoreFromTrash(file: trashedFile, onFailure: { source, error in
            log("Failed to restore \(source.lastPathComponent) from trash: \(error)")
        })
        if let restored, let cloudSync {
            Task.detached(priority: .utility) {
                do {
                    try await cloudSync.markRestored(recordingURL: restored)
                } catch {
                    log("[CloudSync] could not queue restore of \(restored.lastPathComponent): \(error)")
                }
            }
        }
        return restored
    }
}
