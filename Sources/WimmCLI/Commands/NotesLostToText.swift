import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure

/// The notes whose media is gone while their text is still in the sidecar (`lost_media.rs` in the core).
struct LostMedia: Decodable {
    /// Names without an extension, as the sidecars have them.
    let candidates: [String]
    /// Names of which a file has appeared meanwhile: nothing was written for them.
    let taken: [String]
    /// What the command prints.
    let text: String
    /// The same in Markdown, with every name.
    let report: String

    /// With `apply` each candidate becomes `{base}.txt`; nothing else is written.
    static func find(apply: Bool = false, in core: RustCore) throws -> LostMedia {
        try core.ask("lost_media", ["apply": apply])
    }
}

/// `wimm-cli notes lost-to-text`: notes whose media is gone but whose text
/// survives in the sidecar become plain `{base}.txt` notes with a header
/// line (`docs/Note_Content_Resolver_Design_2026-11-10.md`). Dry run by
/// default: reads the library and writes only the report to `logs/`.
/// Also the detector after any cleanup: a non-empty candidate list means
/// something was lost.
struct NotesLostToText: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "lost-to-text",
        abstract: "Turn sidecars whose media is lost into plain .txt notes (dry-run unless --apply)"
    )

    @Flag(name: .long, help: "Create the {base}.txt files. Without it nothing in the library changes.")
    var apply: Bool = false

    @Option(name: .long, help: "Where to write the Markdown report (default: <library>/logs/lost-to-text-<date>.md)")
    var report: String?

    @Flag(name: .long, help: "Apply even though Wimm or Wimm Studio is running")
    var allowRunningApp: Bool = false

    func run() async throws {
        let library = StoragePaths.baseDirectory()
        if apply && !allowRunningApp && isLibraryAppRunning() {
            print("Wimm or Wimm Studio is running. Quit it first (or pass --allow-running-app).")
            throw ExitCode.failure
        }
        let found = try LostMedia.find(apply: apply, in: RustCoreLibrary.open())
        print(found.text)

        let stamp: String = {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            return f.string(from: Date())
        }()
        let reportURL = report.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? library.appendingPathComponent("logs/lost-to-text-\(stamp)\(apply ? "-apply" : "").md")
        try FileManager.default.createDirectory(at: reportURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try found.report.write(to: reportURL, atomically: true, encoding: .utf8)
        print("Report: \(reportURL.path)")
        if !found.taken.isEmpty { throw ExitCode.failure }
    }
}
