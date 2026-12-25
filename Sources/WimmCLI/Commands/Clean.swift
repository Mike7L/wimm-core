import ArgumentParser
import Foundation
import WimmDomain
import WimmInfrastructure

struct Clean: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Reclaim disk space",
        subcommands: [CleanDerived.self]
    )
}

struct CleanDerived: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "derived",
        abstract: "Delete invalid cascaded audio derivatives such as _micro_mini",
        discussion: """
        A derived file is deleted only while its original recording (a non-derived \
        audio file with the same base name in the same directory) still exists. \
        Derived files without one are the note's only remaining audio: they are \
        listed as "orphan, kept" and never deleted, with or without --force.
        """
    )

    @Flag(name: .long, help: "Delete the files immediately")
    var force: Bool = false

    @Flag(name: .long, help: "Also delete legacy _mini files (the retired tier; regenerable as _micro) in Recordings and Trash")
    var mini: Bool = false

    @Flag(name: .long, help: "Print every candidate and orphan instead of the first 20")
    var list: Bool = false

    func run() throws {
        let fm = FileManager.default
        let recDir = FileStore.recordingsDirectory()
        var files: [URL] = try fm.contentsOfDirectory(
            at: recDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )
        if mini {
            // Legacy _mini files also live in Trash (and its subfolders).
            if let enumerator = fm.enumerator(
                at: FileStore.trashDirectory(),
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) {
                while let item = enumerator.nextObject() {
                    guard let url = item as? URL, url.pathExtension.lowercased() == "m4a" else { continue }
                    files.append(url)
                }
            }
        }
        var seen = Set<String>()
        var sizes: [String: Int64] = [:]
        let matches = try files.filter { url in
            guard seen.insert(url.path).inserted else { return false }
            guard DerivedAudioCleanupPlanner.isCandidate(url, includeLegacyMini: mini) else { return false }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { return false }
            sizes[url.path] = Int64(values.fileSize ?? 0)
            return true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        let plan = DerivedAudioCleanupPlanner.plan(candidates: matches, fileManager: fm)
        func size(_ urls: [URL]) -> String {
            ByteCountFormatter.string(fromByteCount: urls.reduce(Int64(0)) { $0 + (sizes[$1.path] ?? 0) }, countStyle: .file)
        }
        func printList(_ urls: [URL]) {
            let shown = list ? urls[...] : urls.prefix(20)
            for url in shown { print(" - \(displayPath(url, container: recDir.deletingLastPathComponent()))") }
            if urls.count > shown.count { print(" ... and \(urls.count - shown.count) more (use --list to see all)") }
        }

        let label = mini ? "Cascaded + legacy _mini derived audio" : "Cascaded derived audio"
        print("\(label): \(plan.deletable.count) file(s) with an original, \(size(plan.deletable))")
        if !plan.orphans.isEmpty {
            print("Orphan, kept (no original audio — the only copy of the note's audio): \(plan.orphans.count) file(s), \(size(plan.orphans))")
        }
        guard force else {
            if !plan.deletable.isEmpty {
                print("To delete:")
                printList(plan.deletable)
            }
            if !plan.orphans.isEmpty {
                print("Orphan, kept:")
                printList(plan.orphans)
            }
            if !plan.deletable.isEmpty { print("Run with --force to delete them.") }
            return
        }

        var deleted = 0
        for url in plan.deletable {
            do {
                try fm.removeItem(at: url)
                deleted += 1
            } catch {
                print("Failed to delete \(url.lastPathComponent): \(error)")
            }
        }
        print("Deleted \(deleted) derived audio file(s); kept \(plan.orphans.count) orphan(s).")
    }

    private func displayPath(_ url: URL, container: URL) -> String {
        let prefix = container.standardizedFileURL.path + "/"
        let path = url.standardizedFileURL.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}
