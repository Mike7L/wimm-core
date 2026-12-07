import Foundation
import WimmDomain

// Whether a note reached iCloud, for the note lists. A read-only view of this
// device's sync ledger (`SyncStateStore`); nothing here queues or uploads.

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

/// The ledger keyed by file name, so a lookup does not depend on how the
/// library path was spelled when the note was queued.
public struct NoteCloudStates: Sendable, Equatable {
    private var byName: [String: NoteCloudState] = [:]
    /// Bases of every ledger file, so a note whose entry names another of its
    /// files (`{base}.heic` beside `{base}.m4a`) is found.
    private var bases: Set<String> = []

    public static let empty = NoteCloudStates()

    private init() {}

    public init(_ state: RecordingSyncState) {
        for entry in state.entries.values {
            guard let cloud = Self.cloudState(of: entry) else { continue }
            // The name comes from the string. A URL made from the ledger's
            // library-relative path asked the system for the working directory
            // and probed the disk, six calls per entry for ~10 000 entries.
            let name = (entry.localRelativePath as NSString).lastPathComponent
            guard !name.isEmpty, name != "/" else { continue }
            byName[name] = cloud
            bases.insert(autoreleasepool {
                let file = URL(fileURLWithPath: "/" + name, isDirectory: false)
                return FileStore.previewImageSessionBase(file) ?? file.deletingPathExtension().lastPathComponent
            })
        }
    }

    public var isEmpty: Bool { byName.isEmpty }

    public func state(of fileURL: URL) -> NoteCloudState {
        if let state = byName[fileURL.lastPathComponent] { return state }
        return bases.contains(fileURL.deletingPathExtension().lastPathComponent) ? .waiting : .notQueued
    }

    /// Nil for an entry that is a delete on its way, not a note in the list.
    static func cloudState(of entry: RecordingSyncEntry) -> NoteCloudState? {
        switch entry.status {
        case .pendingDelete: return nil
        case .uploaded, .downloaded: return .inCloud
        case .pendingUpload: return entry.cloudChangeTag != nil ? .inCloud : .waiting
        case .failed: return entry.cloudChangeTag != nil ? .inCloud : .failed(entry.lastError)
        }
    }
}

extension SyncStateStore {
    public func noteCloudStates() -> NoteCloudStates { NoteCloudStates(snapshot()) }

    /// The states with the ledger revision they were built from, or nil while
    /// the ledger is still at `revision`: a pass that changed no entry (most
    /// 15 s polls) then costs the list nothing.
    public func noteCloudStates(unlessAt revision: UInt64?) -> (states: NoteCloudStates, revision: UInt64)? {
        let current = entriesRevision()
        if current == revision { return nil }
        return (NoteCloudStates(snapshot()), current)
    }
}
