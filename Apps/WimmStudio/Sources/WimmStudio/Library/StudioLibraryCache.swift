import Foundation
import WimmDomain

/// The full library projection between launches: for every note file the
/// stamps of what it was built from and its `StudioLibraryNote`, so a launch
/// builds only the notes whose files changed instead of parsing every sidecar.
///
/// One file outside Recordings, rebuildable at any time. A missing, damaged or
/// older file is not an error: every note is simply built again.
struct StudioLibraryCache: Sendable {
    /// **Raise it with any change that projects an unchanged note file into a
    /// different `StudioLibraryNote`**: `NoteBuilder`, `NoteContent`,
    /// `Note.displayTitle`, `StudioNoteLabel`, `StudioTimeline.Kind.classify`,
    /// `StudioTimeline.minutes`, the canceled flag, the note's date or id.
    /// 3: capture time for legacy Wimm_Stream_ filenames.
    /// 2: `headLength` (the list's bold heading).
    /// Installed builds otherwise keep showing the old form of every note
    /// whose files did not change.
    static let projectionVersion: UInt32 = 3

    /// The file's own layout (`Writer`/`Reader` below).
    private static let layoutVersion: UInt32 = 2
    private static let magic: [UInt8] = Array("WSLP".utf8)

    struct Record: Sendable {
        let path: String
        let stamps: StudioNoteStamps
        /// nil: a canceled note (known, and not listed).
        let entry: StudioLibraryNote?
    }

    let file: URL
    private let projection: UInt32

    /// `projection` is `projectionVersion` everywhere but in a test of the
    /// version rule itself.
    init(file: URL, projection: UInt32 = StudioLibraryCache.projectionVersion) {
        self.file = file; self.projection = projection
    }

    /// The running library's cache (`StoragePaths`: never the real one in a test).
    static var standard: StudioLibraryCache {
        StudioLibraryCache(file: StoragePaths.baseDirectory()
            .appendingPathComponent("Cache/StudioLibrary/projection.bin", isDirectory: false))
    }

    /// A fallback label («Аудиозапись · 14:05») and a date parsed from a file
    /// name both depend on the Mac's time zone and clock format: a cache made
    /// under another one is not reused.
    static var environment: String {
        let sample = Date(timeIntervalSinceReferenceDate: 0).formatted(date: .omitted, time: .shortened)
        return "\(TimeZone.current.identifier)|\(Locale.current.identifier)|\(sample)"
    }

    /// Records by file path; nil when there is nothing usable.
    func load() -> [String: Record]? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return data.withUnsafeBytes { Self.decode($0, projection: projection) }
    }

    func save(_ records: [Record]) {
        let data = Self.encode(records, projection: projection)
        // Note previews: readable by the owner only, as the recall caches are.
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? data.write(to: file, options: .atomic)
    }

    // MARK: - Layout

    private static func encode(_ records: [Record], projection: UInt32) -> Data {
        var writer = Writer()
        writer.data.append(contentsOf: magic)
        writer.put(layoutVersion)
        writer.put(projection)
        writer.put(environment)
        // Folder paths once; a record names its folder by number.
        var folders: [String: UInt32] = [:]
        var folderList: [String] = []
        var folderOfRecord: [UInt32] = []
        folderOfRecord.reserveCapacity(records.count)
        for record in records {
            let folder = StudioNotePath.directory(of: record.path)
            if let known = folders[folder] {
                folderOfRecord.append(known)
            } else {
                let number = UInt32(folderList.count)
                folders[folder] = number
                folderList.append(folder)
                folderOfRecord.append(number)
            }
        }
        writer.put(UInt32(folderList.count))
        for folder in folderList { writer.put(folder) }
        writer.put(UInt32(records.count))
        for (record, folder) in zip(records, folderOfRecord) {
            writer.put(folder)
            writer.put(StudioNotePath.name(of: record.path))
            writer.put(record.stamps.low)
            writer.put(record.stamps.high)
            guard let entry = record.entry else {
                writer.put(UInt8(0))
                continue
            }
            writer.put(UInt8(1))
            withUnsafeBytes(of: entry.id.uuid) { writer.data.append(contentsOf: $0) }
            writer.put(entry.absoluteDate.timeIntervalSinceReferenceDate.bitPattern)
            writer.put(entry.studioTitle)
            writer.put(UInt32(clamping: entry.headLength))
            writer.put(entry.kind.rawValue)
            writer.put(entry.contentKind.rawValue)
            writer.put(entry.minutes.bitPattern)
            switch entry.sidecar {
            case .none: writer.put(UInt8(0))
            case .primary: writer.put(UInt8(1))
            case .legacy: writer.put(UInt8(2))
            case .other(let path):
                writer.put(UInt8(3))
                writer.put(path)
            }
        }
        return writer.data
    }

    private static func decode(_ bytes: UnsafeRawBufferPointer, projection: UInt32) -> [String: Record]? {
        var reader = Reader(bytes: bytes)
        guard bytes.count >= magic.count, bytes.prefix(magic.count).elementsEqual(magic) else { return nil }
        reader.offset = magic.count
        guard reader.uint32() == layoutVersion, reader.uint32() == projection,
              reader.string() == environment,
              let folderCount = reader.uint32(), Int(folderCount) <= bytes.count else { return nil }
        var folders: [String] = []
        for _ in 0..<folderCount {
            guard let folder = reader.string() else { return nil }
            folders.append(folder)
        }
        guard let count = reader.uint32(), Int(count) <= bytes.count else { return nil }
        var records: [String: Record] = [:]
        records.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let folder = reader.uint32(), Int(folder) < folders.count, let name = reader.string(),
                  let low = reader.uint64(), let high = reader.uint64(), let listed = reader.uint8() else { return nil }
            let path = folders[Int(folder)] + "/" + name
            let stamps = StudioNoteStamps(low: low, high: high)
            guard listed != 0 else {
                records[path] = Record(path: path, stamps: stamps, entry: nil)
                continue
            }
            guard listed == 1, let id = reader.uuid(), let date = reader.uint64(), let title = reader.string(),
                  let headLength = reader.uint32(),
                  let kind = reader.string().flatMap(StudioTimeline.Kind.init(rawValue:)),
                  let contentKind = reader.string().flatMap(NoteContent.Kind.init(rawValue:)),
                  let minutes = reader.uint64(), let sidecarCode = reader.uint8() else { return nil }
            let sidecar: StudioLibraryNote.Sidecar
            switch sidecarCode {
            case 0: sidecar = .none
            case 1: sidecar = .primary
            case 2: sidecar = .legacy
            case 3:
                guard let other = reader.string() else { return nil }
                sidecar = .other(other)
            default: return nil
            }
            let entry = StudioLibraryNote(
                id: id, path: path, sidecar: sidecar,
                absoluteDate: Date(timeIntervalSinceReferenceDate: Double(bitPattern: date)),
                studioTitle: title, headLength: Int(headLength), kind: kind, contentKind: contentKind, minutes: Double(bitPattern: minutes))
            records[path] = Record(path: path, stamps: stamps, entry: entry)
        }
        return reader.offset == bytes.count ? records : nil
    }

    /// Little-endian integers; a string is its UTF-8 length, then the bytes.
    private struct Writer {
        var data = Data()

        mutating func put(_ value: UInt8) { data.append(value) }

        mutating func put(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        mutating func put(_ value: UInt64) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }

        mutating func put(_ value: String) {
            var value = value
            value.withUTF8 { utf8 in
                put(UInt32(utf8.count))
                data.append(contentsOf: utf8)
            }
        }
    }

    /// Every read is bounds-checked: a cut or foreign file ends in nil.
    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        private mutating func take(_ count: Int) -> UnsafeRawBufferPointer? {
            guard count >= 0, count <= bytes.count - offset else { return nil }
            defer { offset += count }
            return UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)])
        }

        mutating func uint8() -> UInt8? { take(1)?.first }

        mutating func uint32() -> UInt32? {
            take(4).map { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        }

        mutating func uint64() -> UInt64? {
            take(8).map { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        }

        mutating func uuid() -> UUID? {
            take(16).map { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        }

        mutating func string() -> String? {
            guard let count = uint32(), let utf8 = take(Int(count)) else { return nil }
            return String(decoding: utf8, as: UTF8.self)
        }
    }
}
