import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure

struct Sync: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Look after the iCloud sync ledger",
        subcommands: [PruneFailed.self]
    )

    /// Drops failed uploads whose file is gone and that never reached iCloud.
    struct PruneFailed: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "prune-failed",
            abstract: "Remove failed ledger entries whose file is gone (dry-run unless --apply)"
        )

        @Flag(name: .long, help: "Remove the entries from the sync ledger")
        var apply: Bool = false

        @Flag(name: .long, help: "List every entry that would be removed")
        var verbose: Bool = false

        private struct Prune: RustCoreRequest {
            let op = "sync_prune"
            let apply: Bool

            struct Entry: Decodable { let id: String; let path: String }
            struct Answer: Decodable {
                let entries: Int
                let failed: Int
                let remove: [Entry]
                /// Why each of the other failed ones stays.
                let kept: [String: [Entry]]
                let removed: Int
            }
        }

        mutating func run() async throws {
            // The ledger has one writer at a time; the core refuses a second one as well.
            if apply, isLibraryAppRunning() {
                print("Quit Wimm / Wimm Studio first: they write the same sync ledger.")
                throw ExitCode.failure
            }
            let plan: Prune.Answer = try RustCoreLibrary.open().call(Prune(apply: apply))
            print("Ledger prune \(apply ? "APPLY" : "dry-run")")
            print("Ledger entries: \(plan.entries), failed: \(plan.failed)")
            print("\(apply ? "To remove" : "Would remove") (file gone, never reached iCloud): \(plan.remove.count)")
            if verbose { plan.remove.forEach { print("  \($0.id)  \($0.path)") } }
            for (reason, entries) in plan.kept.sorted(by: { $0.key < $1.key }) where !entries.isEmpty {
                print("Kept, \(reason): \(entries.count)")
                entries.forEach { print("  \($0.id)  \($0.path)") }
            }
            print(apply ? "Removed \(plan.removed) entries; \(plan.entries - plan.removed) left."
                : "Nothing written. Re-run with --apply to remove \(plan.remove.count) entries.")
        }
    }
}

/// Wimm (`Wimm`) or Studio (`wimm-studio`) is running; `pgrep` keeps AppKit out of the CLI.
func isLibraryAppRunning() -> Bool {
    for name in ["Wimm", "wimm-studio"] {
        let process = Foundation.Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", name]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { continue }
        process.waitUntilExit()
        if process.terminationStatus == 0 { return true }
    }
    return false
}
