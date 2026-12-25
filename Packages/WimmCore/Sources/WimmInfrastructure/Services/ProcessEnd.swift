#if os(macOS)
import Foundation

/// The end of a program that this process started. `Process.waitUntilExit` turns the run loop of the thread it is on,
/// and on a thread of Swift's own pool that loop can miss the end and never return.
public struct ProcessEnd: Sendable {
    private let group = DispatchGroup()

    /// Starts the program; its `terminationHandler` is used up.
    public init(starting process: Process) throws {
        let group = group
        group.enter()
        process.terminationHandler = { _ in group.leave() }
        do { try process.run() } catch {
            process.terminationHandler = nil
            group.leave()
            throw error
        }
    }

    /// Also a cancelled task waits: whoever cancels stops the program.
    public func wait() async {
        await withCheckedContinuation { done in
            group.notify(queue: .global()) { done.resume() }
        }
    }

    /// Holds the thread.
    public func waitHere() {
        group.wait()
    }
}
#endif
