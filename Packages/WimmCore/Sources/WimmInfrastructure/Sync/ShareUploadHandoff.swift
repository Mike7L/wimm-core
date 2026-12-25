import Foundation
import os
import WimmDomain

/// A note that an iPhone extension made and sends to iCloud itself, so that the Mac has it within seconds: the share
/// extension's, or one saved through the phone relay. An extension never writes the sync ledger, which is the app's. It
/// leaves a file per note, before the upload and again after it, and the app's next pass takes it over
/// (`Rust/crates/wimm-core/src/sync/handoff.rs`).
public enum ShareUploadHandoff {
    private struct Leave: RustCoreRequest {
        let op = "share_leave"
        let file: String
        struct Answer: Decodable {
            /// Nil: there is no such note.
            let id: String?
            let is_sent: Bool
        }
    }

    private struct Plan: RustCoreRequest {
        let op = "share_plan"
        let file: String
        let head: SyncHead?
        struct Answer: Decodable {
            /// Seconds that CloudKit still asks to wait.
            let wait: Double?
            let save: SyncPlan?
            /// The app took it over meanwhile, or it went before.
            let sent: Bool?
        }
    }

    private struct Sent: RustCoreRequest {
        let op = "share_sent"
        let receipt: String
        let tag: String?
        let origin: String
    }

    private struct Failed: RustCoreRequest {
        let op = "share_failed"
        let error: SyncCloudError
    }

    /// "Queue it" for the app's next pass.
    static func leave(for file: URL, core: RustCore) {
        do {
            let _: Leave.Answer = try core.sync(Leave(file: file.lastPathComponent))
        } catch {
            log("[CloudSync] no hand-off left: \(error)")
        }
    }

    /// Sends the note now. On a failure (offline, killed, asked to wait) the hand-off stays and the app sends it.
    /// `origin` names the extension in the log.
    @discardableResult
    public static func upload(_ note: URL, core: RustCore, cloud: any SyncCloud, from origin: String = "share") async -> Bool {
        let file = note.lastPathComponent
        do {
            try PrivateMode.checkCloudEgress(provider: "iCloud")
            let left: Leave.Answer = try core.sync(Leave(file: file))
            if left.is_sent { return true }
            guard let id = left.id else { return false }
            let head = try await cloud.head(of: id)
            let plan: Plan.Answer = try core.sync(Plan(file: file, head: head))
            if plan.sent == true { return true }
            guard let save = plan.save else {
                log("[CloudSync] \(origin) upload \(id) waits for the app")
                return false
            }
            guard let saved = try await cloud.save(save, as: id, over: head) else { return false }
            let done: SyncDone = try core.sync(Sent(receipt: save.receipt, tag: saved.tag, origin: origin))
            for line in done.log { log(line) }
            return true
        } catch {
            let _: Empty? = try? core.sync(Failed(error: SyncCloudError(error)))
            log("[CloudSync] \(origin) upload failed, the app sends it: \(error)")
            return false
        }
    }

    /// The same for an extension with little time left: false once `seconds` have passed. The upload is not stopped
    /// then; if the process lives long enough it still notes its result.
    public static func upload(
        _ note: URL, core: RustCore, cloud: any SyncCloud, from origin: String, within seconds: TimeInterval
    ) async -> Bool {
        let answered = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let answer: @Sendable (Bool) -> Void = { value in
                let isFirst = answered.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if isFirst { continuation.resume(returning: value) }
            }
            Task.detached(priority: .userInitiated) {
                answer(await upload(note, core: core, cloud: cloud, from: origin))
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                answer(false)
            }
        }
    }
}
