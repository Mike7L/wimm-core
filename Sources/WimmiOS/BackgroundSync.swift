#if os(iOS)
import BackgroundTasks
import Foundation
import os
import WimmDomain
import WimmInfrastructure

/// Schedules a BGProcessingTask that uploads pending recordings (and pulls
/// remote changes) while the app is in the background, so sync no longer
/// depends on the app staying open.
enum BackgroundSync {
    static let taskIdentifier = "com.micha.wimm.sync"

    /// Must be called before the app finishes launching.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let task = task as? BGProcessingTask else { return }
            handle(task: task)
        }
    }

    /// The earliest a background run may start after it is asked for. Without
    /// one, each run asked for the next at once and the app was relaunched
    /// about every 30 minutes all night. A note made in between goes up when
    /// it is finished, and pushes pull other devices' notes.
    static let minimumInterval: TimeInterval = 3 * 3600

    /// Ask the system for a background run. Safe to call repeatedly —
    /// resubmitting the same identifier replaces the pending request.
    static func schedule() {
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: minimumInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
            print("[BackgroundSync] scheduled \(taskIdentifier)")
        } catch {
            // BGTaskScheduler.Error.unavailable fires on the simulator — expected.
            print("[BackgroundSync] submit failed: \(error)")
        }
    }

    private static func handle(task: BGProcessingTask) {
        ProcessWake.note("background task")
        // Chain the next run before doing any work.
        schedule()

        let work = Task {
            var success = true
            if let service = CloudRecordingSyncService.live() {
                do {
                    try await service.syncNow()
                } catch {
                    print("[BackgroundSync] sync failed: \(error)")
                    success = false
                }
            }
            task.setTaskCompleted(success: success)
        }

        // On expiration cancel the work; syncNow throws CancellationError and
        // the task completes with success=false, so the system retries later.
        task.expirationHandler = {
            work.cancel()
        }
    }
}

/// Why this process is running, logged once: a background task, a push, a
/// record shortcut or the user opening the app. Only the app opened runs
/// the launch work (`AppState.cameToForeground`).
enum ProcessWake {
    private static let noted = OSAllocatedUnfairLock(initialState: false)

    static func note(_ reason: String) {
        let first = noted.withLock { done -> Bool in
            defer { done = true }
            return !done
        }
        if first { log("[Launch] process woken by \(reason)") }
    }
}
#endif
