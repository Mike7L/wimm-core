import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// The core writes only under the run's lock, which the dispatcher and a file session hold.
extension SecretaryPacket {
    func applyLocked(_ check: ReplyCheck, core: RustCore) throws -> SecretaryResult {
        let lock = try SecretaryRunLock.acquire(in: task.workspace.runsDirectory, runID: task.id)
        defer { lock.release() }
        return try XCTUnwrap(apply(check, comment: "test", core: core).result)
    }
}

extension SecretaryDispatcher {
    func runPacket(task: SecretaryTask, clock: SecretaryStageClock = SecretaryStageClock(),
                   onEvent: @escaping @Sendable (SecretaryEvent) -> Void) async throws -> SecretaryExecution {
        let lock = try SecretaryRunLock.acquire(in: task.workspace.runsDirectory, runID: task.id)
        defer { lock.release() }
        var applied: SecretaryPacket.Applied?
        return try await runPacket(task: task, before: nil, clock: clock, applied: &applied, onEvent: onEvent)
    }
}
