import Foundation

/// The workspace source registry (`<document>.sources.json`), parsed and checked once.
///
/// The registry lives in the workspace, which the outside agent may edit, so a malformed
/// row or a duplicate `source_id` is a thrown `Failure("registry: …")` naming the row,
/// never a crash of the host. Rows stay dictionaries: unknown fields survive untouched
/// and are written back exactly as they were.
struct SecretaryRegistry {
    static let statuses = ["applied", "duplicate", "noise", "pending", "failed"]

    /// Every row has a unique `S<n>` `source_id`, a known `status` and a string `path`.
    let rows: [[String: Any]]
    let byID: [String: [String: Any]]

    static func url(document: URL) -> URL {
        document.deletingPathExtension().appendingPathExtension("sources.json")
    }

    /// The registry before a run, in the run's folder.
    static let snapshotName = "registry-before-agent.json.lzfse"

    /// Whether a row's field says yes; anything but `false` and nothing does.
    static func flag(_ value: Any?) -> Bool { value is NSNull || value == nil ? false : (value as? Bool ?? true) }

    static func parse(_ data: Data) throws -> SecretaryRegistry {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw Failure("registry: not valid JSON (\(error.localizedDescription))") }
        guard let root = object as? [String: Any] else { throw Failure("registry: top level is not an object") }
        guard let value = root["sources"] else { throw Failure("registry: no sources array") }
        guard let list = value as? [Any] else { throw Failure("registry: sources is not an array") }
        var rows: [[String: Any]] = [], byID: [String: [String: Any]] = [:]
        rows.reserveCapacity(list.count)
        for (index, element) in list.enumerated() {
            let at = "registry: sources[\(index)]"
            guard let row = element as? [String: Any] else { throw Failure("\(at) is not an object") }
            guard let rawID = row["source_id"] else { throw Failure("\(at): missing source_id") }
            guard let id = rawID as? String else { throw Failure("\(at): source_id is not a string") }
            guard number(id) != nil else { throw Failure("\(at): source_id \(quoted(id)) is not S<number>") }
            guard byID[id] == nil else { throw Failure("\(at): duplicate source_id \(id)") }
            guard let rawStatus = row["status"] else { throw Failure("\(at) (\(id)): missing status") }
            guard let status = rawStatus as? String else { throw Failure("\(at) (\(id)): status is not a string") }
            guard statuses.contains(status) else {
                throw Failure("\(at) (\(id)): unknown status \(quoted(status)); expected one of \(statuses.joined(separator: ", "))")
            }
            guard let path = row["path"] else { throw Failure("\(at) (\(id)): missing path") }
            guard path is String else { throw Failure("\(at) (\(id)): path is not a string") }
            rows.append(row); byID[id] = row
        }
        return SecretaryRegistry(rows: rows, byID: byID)
    }

    /// `S<n>` → n, within `Int` and below `Int.max` so the next id still fits.
    static func number(_ id: String) -> Int? {
        // `^S[0-9]+$` byte by byte: a regular expression per row was measurable on ~8k rows.
        // (`$` also matched before a final newline, which `Int` then rejected anyway.)
        let digits = id.utf8.dropFirst()
        guard id.utf8.first == UInt8(ascii: "S"), !digits.isEmpty,
              digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
              let number = Int(id.dropFirst()), number < Int.max else { return nil }
        return number
    }

    private static func quoted(_ text: String) -> String { "\"\(text.prefix(80))\"" }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
