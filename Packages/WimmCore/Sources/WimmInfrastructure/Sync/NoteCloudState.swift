import Foundation
import WimmDomain

// Whether a note reached iCloud, for the note lists. A read-only view of this
// device's sync ledger (the Rust core's `sync/ledger.rs`); nothing here queues or uploads.

public enum NoteCloudState: Sendable, Equatable {
    /// The cloud holds the note: uploaded from here or downloaded from it. A
    /// later local edit still on its way up keeps this state.
    case inCloud
    /// Queued and not uploaded yet (offline, quota, the next pass), or the
    /// ledger holds another file of the note (its screenshot, an old
    /// extension) that the next pass replaces with the note's own media.
    case waiting
    /// The last upload failed and the cloud has no copy.
    case failed(String?)
    /// The ledger has no entry: the note was never queued.
    case notQueued

    public var systemImage: String {
        switch self {
        case .inCloud: "checkmark.icloud"
        case .waiting: "icloud.and.arrow.up"
        case .failed: "exclamationmark.icloud"
        case .notQueued: "icloud.slash"
        }
    }

    /// The least settled of several notes (a photo run in one row).
    public static func worst(_ states: [NoteCloudState]) -> NoteCloudState {
        states.max { $0.rank < $1.rank } ?? .inCloud
    }

    private var rank: Int {
        switch self {
        case .inCloud: 0
        case .waiting: 1
        case .notQueued: 2
        case .failed: 3
        }
    }

    public var title: String {
        switch self {
        case .inCloud: "В iCloud"
        case .waiting: "Ждёт отправки в iCloud"
        case .failed(let error): error.map { "Не ушла в iCloud: \($0)" } ?? "Не ушла в iCloud"
        case .notQueued: "Не в очереди iCloud"
        }
    }
}

/// The ledger by file name, so a lookup does not depend on how the library path was spelled when the note was queued.
public struct NoteCloudStates: Sendable, Equatable {
    private var byName: [String: NoteCloudState] = [:]
    /// Bases of every file of the ledger: an entry may name another of a note's files (`{base}.heic` beside `{base}.m4a`).
    private var bases: Set<String> = []

    public static let empty = NoteCloudStates()

    private init() {}

    init(_ ledger: SyncStates.Answer) {
        byName = (ledger.states ?? [:]).compactMapValues { state in
            switch state {
            case "inCloud": .inCloud
            case "waiting": .waiting
            case "failed": .failed(nil)
            default: nil
            }
        }
        for (name, error) in ledger.errors ?? [:] { byName[name] = .failed(error) }
        bases = Set(ledger.bases ?? []).union(byName.keys.map { ($0 as NSString).deletingPathExtension })
    }

    public var isEmpty: Bool { byName.isEmpty }

    public func state(of fileURL: URL) -> NoteCloudState {
        if let state = byName[fileURL.lastPathComponent] { return state }
        return bases.contains(fileURL.deletingPathExtension().lastPathComponent) ? .waiting : .notQueued
    }
}
