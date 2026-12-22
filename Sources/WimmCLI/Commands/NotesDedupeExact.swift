import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// `wimm-cli notes dedupe-exact --workspace ~/Projects/_ME`: notes whose file is
/// byte-identical keep one copy; the others go to Trash, their S (if any) now
/// points at the kept note. Dry run by default; needs Wimm and Studio closed.
struct NotesDedupeExact: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dedupe-exact",
        abstract: "Keep one copy of notes with byte-identical files and trash the rest (dry-run unless --apply)"
    )

    @Option(name: .long, help: "Secretary workspace root (_ME). Required with --apply.")
    var workspace: String?

    @Flag(name: .long, help: "Write. Without it nothing changes.")
    var apply: Bool = false

    @Option(name: .long, help: "Process only the first N eligible groups")
    var limit: Int?

    @Flag(name: .long, help: "Apply even though Wimm or Wimm Studio is running")
    var allowRunningApp: Bool = false

    func run() async throws {
        if apply && !allowRunningApp && NotesSplitAttachments.desktopAppIsRunning() {
            print("Wimm or Wimm Studio is running. Quit it first (or pass --allow-running-app).")
            throw ExitCode.failure
        }
        if apply && workspace == nil { throw ValidationError("--workspace is required with --apply.") }
        let options = ExactDuplicateMerge.Options(
            workspace: workspace.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) },
            backupDirectory: StoragePaths.baseDirectory().appendingPathComponent("repair-backups", isDirectory: true),
            apply: apply, limit: limit)
        let report = try await ExactDuplicateMerge.run(options: options)

        print(apply ? "APPLIED" : "DRY RUN (nothing changed)")
        func label(_ copy: ExactDuplicateMerge.Copy) -> String {
            let tags = [copy.source, copy.status].compactMap { $0 }
            return tags.isEmpty ? copy.name : "\(copy.name) [\(tags.joined(separator: " "))]"
        }
        var counts: [String: Int] = [:]
        var trashed = 0
        for row in report.rows {
            let key: String
            switch row.outcome {
            case .wouldMerge: key = "would merge"; trashed += row.drop.count
            case .merged: key = "merged"; trashed += row.drop.count
            case .skipped(let why): key = "skipped: \(why)"
            case .failed(let why): key = "FAILED: \(why)"
            }
            counts[key.hasPrefix("skipped") ? "skipped" : key, default: 0] += 1
            print("\(key)\tkeep \(label(row.keep))\t<- \(row.drop.map(label).joined(separator: ", "))")
        }
        for (key, n) in counts.sorted(by: { $0.key < $1.key }) { print("\(n)\tgroups \(key)") }
        print("\(trashed)\tcopies \(apply ? "trashed" : "to trash")")
        if let log = report.trashLog {
            print("Next: queue cloud tombstones for the trashed notes:")
            print("  wimm-cli sync tombstone-trash --apply --from-log \"\(log.path)\"")
        }
        if report.rows.contains(where: { if case .failed = $0.outcome { return true } else { return false } }) {
            throw ExitCode.failure
        }
    }
}
