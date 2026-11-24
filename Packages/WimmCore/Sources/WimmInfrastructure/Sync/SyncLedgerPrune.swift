import Foundation
import WimmDomain

/// Finds ledger entries that can only fail forever: an upload that never
/// reached iCloud and whose file is gone. Every sync retried them with
/// `missingPrimaryFile`.
///
/// Only `failed` entries are touched. An `uploaded`/`downloaded` entry without
/// a file is what keeps a note deleted here from being downloaded again while
/// its cloud record is alive, so those stay.
public enum SyncLedgerPrune {
    public enum KeepReason: String, CaseIterable, Sendable {
        /// The record exists in iCloud; dropping the entry would download it again.
        case reachedCloud = "reached iCloud"
        /// The note lives in Recordings under another name.
        case renamed = "note is in Recordings under another name"
    }

    public struct Plan: Sendable {
        public var failed = 0
        public var remove: [RecordingSyncEntry] = []
        public var kept: [KeepReason: [RecordingSyncEntry]] = [:]
    }

    public static func plan(ledger: RecordingSyncState) -> Plan {
        plan(
            ledger: ledger,
            localSyncIDs: Set(CloudRecordingSyncService.indexLocalSyncIDs().keys),
            fileExists: { FileManager.default.fileExists(atPath: FileStore.resolveRelativePath($0).path) }
        )
    }

    static func plan(
        ledger: RecordingSyncState,
        localSyncIDs: Set<String>,
        fileExists: (String) -> Bool
    ) -> Plan {
        var plan = Plan()
        let failed = ledger.entries.values
            .filter { $0.status == .failed }
            .sorted { $0.localRelativePath < $1.localRelativePath }
        plan.failed = failed.count
        for entry in failed {
            if !entry.localRelativePath.isEmpty, fileExists(entry.localRelativePath) { continue }
            if localSyncIDs.contains(entry.syncId.rawValue) {
                plan.kept[.renamed, default: []].append(entry)
            } else if entry.cloudChangeTag != nil {
                plan.kept[.reachedCloud, default: []].append(entry)
            } else {
                plan.remove.append(entry)
            }
        }
        return plan
    }
}
