import Foundation
import WimmSecretary

/// `wimm-cli doc --text`: the document's own Markdown with a `[bN]` block ID before each
/// block, and one `==` status line per section or query, so an agent reads it as it is
/// instead of writing a JSON parser. Status lines name the next call for what was left out.
enum DocText {
    typealias Reader = SecretaryDocumentReader

    static func outline(_ headings: [Reader.Heading], version: String) -> String {
        var lines = ["version \(version) · \(headings.count) headings · [id] heading (subtree bytes)"]
        lines += headings.map { "[\($0.id)] \($0.title) (\($0.bytes))" }
        return lines.joined(separator: "\n")
    }

    static func sections(_ read: Reader.MultiSectionRead, offset: Int, version: String) -> String {
        var parts = ["version \(version)"]
        for entry in read.sections {
            let r = entry.read
            switch r.status {
            case "complete", "partial":
                let first = min(max(0, offset), r.totalBlocks), last = first + r.blocks.count - 1
                var status = "== section \(quoted(entry.query)) → [\(r.heading?.id ?? "?")]: \(r.status), blocks \(first)–\(last) of \(r.totalBlocks)"
                if let next = r.nextOffset {
                    status += "; continue: doc section \(quoted(r.heading?.id ?? entry.query)) --offset \(next)"
                }
                parts.append(status)
                parts.append(r.blocks.map(block).joined(separator: "\n\n"))
            default:
                var status = "== section \(quoted(entry.query)): \(r.status)"
                if !r.matches.isEmpty {
                    status += "; candidates: " + r.matches.map { "[\($0.id)] \($0.title)" }.joined(separator: "; ")
                }
                parts.append(status)
            }
        }
        if !read.notRead.isEmpty {
            parts.append("== not read, budget spent: " + read.notRead.map(quoted).joined(separator: ", ") + " — ask for them in the next call")
        }
        return parts.joined(separator: "\n\n")
    }

    static func find(_ read: Reader.MultiFindRead, version: String) -> String {
        var status = ["version \(version)"]
        for report in read.reports {
            var line = "== find \(quoted(report.query)): \(report.status)"
            if !report.omittedForBudget.isEmpty {
                line += "; left out for budget: " + report.omittedForBudget.joined(separator: " ") + " (doc blocks)"
            }
            if !report.unmatchedTerms.isEmpty { line += "; words found nowhere: " + report.unmatchedTerms.joined(separator: ", ") }
            status.append(line)
        }
        return ([status.joined(separator: "\n")] + grouped(read.blocks)).joined(separator: "\n\n")
    }

    static func blocks(_ blocks: [Reader.Block], missing: [String], leftOut: [String], version: String) -> String {
        var status = ["version \(version)"]
        if !missing.isEmpty { status.append("== not found: " + missing.joined(separator: " ")) }
        if !leftOut.isEmpty { status.append("== left out, over --max-chars: " + leftOut.joined(separator: " ") + " — ask for them in the next call") }
        return ([status.joined(separator: "\n")] + grouped(blocks)).joined(separator: "\n\n")
    }

    /// Search and block reads arrive without their chapter: a `-- path` line names the
    /// headings above a block, printed only when it differs from the place the previous
    /// block left the reader in (after a heading block, that place includes the heading).
    private static func grouped(_ blocks: [Reader.Block]) -> [String] {
        var parts: [String] = [], place: String?
        for b in blocks {
            if let path = b.path, path != place { parts.append("-- \(path)") }
            if let line = b.text.split(separator: "\n", maxSplits: 1).first, line.hasPrefix("#") {
                let heading = String(line.prefix(200))
                place = b.path.map { "\($0) › \(heading)" } ?? heading
            } else {
                place = b.path
            }
            parts.append(block(b))
        }
        return parts
    }

    /// A block's own trailing blank lines are dropped: blocks are joined by one blank line.
    private static func block(_ b: Reader.Block) -> String {
        var text = Substring(b.text)
        while let last = text.last, last.isWhitespace { text.removeLast() }
        return "[\(b.id)] \(text)"
    }

    private static func quoted(_ s: String) -> String { "\"\(s)\"" }
}
