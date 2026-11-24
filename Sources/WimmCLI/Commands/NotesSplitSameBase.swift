import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure

/// `wimm-cli notes split-same-base`: one note = one media for two different
/// files that share a base name and so one sidecar (`Letter.pdf` + `Letter.docx`).
/// The file the sidecar describes keeps it; the other becomes `{base}_{ext}.{ext}`
/// with a sidecar of its own (`SameBaseSplit`). Dry-run by default; the dry run
/// reads the library and writes only the JSON report (outside the library).
struct NotesSplitSameBase: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "split-same-base",
        abstract: "Give each of two different files with one base name a note of its own (dry-run unless --apply)"
    )

    @Flag(name: .long, help: "Move files and write sidecars. Without it nothing in the library changes.")
    var apply: Bool = false

    @Option(name: .long, help: "Where to write the JSON report (default: the backup folder with --apply, a temp file otherwise)")
    var report: String?

    @Flag(name: .long, help: "Apply even though Wimm or Wimm Studio is running (they may write the same sidecars)")
    var allowRunningApp: Bool = false

    func run() async throws {
        let library = StoragePaths.baseDirectory()
        if apply && !allowRunningApp && NotesSplitAttachments.desktopAppIsRunning() {
            print("Wimm or Wimm Studio is running. Quit it first (or pass --allow-running-app).")
            throw ExitCode.failure
        }
        let stamp = Self.stamp()
        let backup = apply
            ? library.appendingPathComponent("repair-backups/split-same-base-\(stamp)", isDirectory: true)
            : nil
        let result = try SameBaseSplit.run(apply: apply, backupDirectory: backup, library: library)

        let reportURL: URL
        if let report {
            reportURL = URL(fileURLWithPath: (report as NSString).expandingTildeInPath)
        } else if let backup {
            reportURL = backup.appendingPathComponent("report.json")
        } else {
            reportURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("split-same-base-dry-run-\(stamp).json")
        }
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(result).write(to: reportURL, options: .atomic)

        print(apply ? "APPLIED to \(library.path)" : "DRY RUN (nothing changed) on \(library.path)")
        let counts = result.byAction.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        print("Files hidden behind another file of their base: \(result.items.count) (\(counts.isEmpty ? "-" : counts)); failed: \(result.failed)")
        for item in result.items {
            var line = "  \(item.action) \(item.file)"
            if let target = item.target { line += " → \(target)" }
            if let reason = item.reason { line += " (\(reason))" }
            line += "; keeps sidecar: \(item.owner ?? "-") [\(item.ownerBy ?? "-")]"
            line += "; shown: \(item.shownBefore ?? "-") → \(item.shownAfter ?? "-")"
            if let moved = item.markMoved { line += "; mark \(moved)" }
            if let error = item.error { line += "; ERROR \(error)" }
            print(line)
        }
        print("Report: \(reportURL.path)")
        if let backup { print("Backups: \(backup.path)") }
        if result.failed > 0 { throw ExitCode.failure }
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
