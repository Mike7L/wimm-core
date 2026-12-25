import Foundation
import WimmDomain

/// Trash requests from an agent (`wimm notes trash --apply` on the Mac, or carried here from a mirror): the user asked
/// for these notes to go. The CLI moves no library file; Studio, the only program that reaches iCloud, carries a request
/// out with its own delete and answers with a receipt. The queue and its rules are `Rust/crates/wimm-core/src/trash.rs`.
public enum NoteTrashRequests {
    /// Darwin notify name the CLI posts after it queued a request.
    public static let wakeName = "com.micha.wimm.studio.trashRequests"

    private struct Claim: RustCoreRequest {
        let op = "trash_claim"
        struct Answer: Decodable { let request: Request? }
        struct Request: Decodable {
            let id: String
            /// Those that may go. The core answers for the others itself.
            let names: [String]
        }
    }

    private struct Finish: RustCoreRequest {
        let op = "trash_finish"
        let id: String
        let notes: [NoteResult]
        struct Answer: Decodable { let receipt: Receipt }
        struct Receipt: Decodable {
            let status: String
            let notes: [NoteResult]
        }
    }

    struct NoteResult: Codable {
        let name: String
        /// `trashed` or `refused`.
        let result: String
        var cloud: NoteTrash.CloudOutcome?
        var reason: String?
    }

    /// Carries out every waiting request once. Returns how many notes went. Callers run it one at a time.
    public static func runPending(cloudSync: CloudRecordingSyncService?) async -> Int {
        guard let core = RustCore.current else { return 0 }
        var trashed = 0
        do {
            while let request = try (core.call(Claim()) as Claim.Answer).request {
                var done: [NoteResult] = []
                for name in request.names {
                    if CaptureInProgress.contains(FileStore.recordingsDirectory().appendingPathComponent(name)) {
                        done.append(NoteResult(name: name, result: "refused", reason: "being recorded"))
                        continue
                    }
                    let outcome = await NoteTrash.moveToTrashReporting(name, cloudSync: cloudSync)
                    // Without a result the core says that the note could not be moved.
                    if outcome.isTrashed { done.append(NoteResult(name: name, result: "trashed", cloud: outcome.cloud)) }
                }
                let answer: Finish.Answer = try core.call(Finish(id: request.id, notes: done))
                let gone = answer.receipt.notes.filter { $0.result == "trashed" }.count
                trashed += gone
                log("[TrashRequest] \(request.id) \(answer.receipt.status): trashed=\(gone) refused=\(answer.receipt.notes.count - gone)")
            }
        } catch {
            // A request that was taken is carried on with the next time.
            log("[TrashRequest] stopped: \(error)")
        }
        return trashed
    }
}
