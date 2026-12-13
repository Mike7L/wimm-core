#if os(iOS)
import Foundation

enum RecordingReadyCue {
    static func hasCompleteFrame(in file: FileHandle) -> Bool {
        guard let length = try? file.seekToEnd(), length >= 7 else { return false }
        do {
            try file.seek(toOffset: 0)
            guard let header = try file.read(upToCount: 7),
                  let frameLength = firstFrameLength(header) else { return false }
            return length >= frameLength
        } catch {
            return false
        }
    }

    /// ADTS frame length includes the header and any CRC bytes.
    static func firstFrameLength(_ bytes: Data) -> Int? {
        guard bytes.count == 7 else { return nil }
        let header = Array(bytes)
        guard header[0] == 0xff, header[1] & 0xf6 == 0xf0,
              (header[2] >> 2) & 0x0f < 13 else { return nil }
        let length = (Int(header[3] & 3) << 11) | (Int(header[4]) << 3) | Int(header[5] >> 5)
        let headerLength = header[1] & 1 == 1 ? 7 : 9
        return length > headerLength ? length : nil
    }
}
#endif
