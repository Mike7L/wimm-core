import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Wire protocol shared between `TeraWorkerClient` (in `WimmInfrastructure`), Studio Web
/// (`teraWorker.ts`), and the standalone `WimmTera` helper process.
///
/// Framing (little-endian):
/// - Request:  `[u32 jsonLen][UTF-8 JSON request]`
/// - Response: `[u32 jsonLen][UTF-8 JSON response][u32 payloadLen][raw Float32 LE samples]`
///
/// When `outPath` is set on a `synthesize` request, `WimmTera` writes a 16-bit PCM WAV file
/// atomically to `outPath` and sends `payloadLen = 0`. Otherwise the payload carries
/// `sampleCount` little-endian IEEE 754 `Float` samples at 44.1 kHz mono.
public enum TeraWorkerProtocol {
    public static let version = 1
    public static let maxHeaderBytes = 2 * 1024 * 1024
    /// Up to ~6 minutes of 44.1 kHz mono Float32 (~64 MB).
    public static let maxPayloadBytes = 64 * 1024 * 1024
}

public enum TeraWorkerOp: String, Codable, Sendable {
    case ping
    case prepare
    case synthesize
    case unload
}

public enum TeraWorkerQoS: String, Codable, Sendable {
    case background
    case utility
    case `default`
}

public struct TeraWorkerRequest: Codable, Sendable, Equatable {
    public let id: UInt64
    public let op: TeraWorkerOp
    public let modelDir: String?
    public let text: String?
    public let voice: String?
    public let speed: Float?
    public let seed: UInt64?
    public let outPath: String?
    public let qos: TeraWorkerQoS?
    public let warmAccentor: Bool?
    public let warmSynth: Bool?

    public init(
        id: UInt64,
        op: TeraWorkerOp,
        modelDir: String? = nil,
        text: String? = nil,
        voice: String? = nil,
        speed: Float? = nil,
        seed: UInt64? = nil,
        outPath: String? = nil,
        qos: TeraWorkerQoS? = nil,
        warmAccentor: Bool? = nil,
        warmSynth: Bool? = nil
    ) {
        self.id = id
        self.op = op
        self.modelDir = modelDir
        self.text = text
        self.voice = voice
        self.speed = speed
        self.seed = seed
        self.outPath = outPath
        self.qos = qos
        self.warmAccentor = warmAccentor
        self.warmSynth = warmSynth
    }
}

public struct TeraWorkerResponse: Codable, Sendable, Equatable {
    public let id: UInt64
    public let ok: Bool
    public let error: String?
    public let loaded: Bool?
    public let sampleRate: Int?
    public let sampleCount: Int?
    public let audioSeconds: Double?
    public let synthSeconds: Double?
    public let timings: TeraLoadTimings?

    public init(
        id: UInt64,
        ok: Bool,
        error: String? = nil,
        loaded: Bool? = nil,
        sampleRate: Int? = nil,
        sampleCount: Int? = nil,
        audioSeconds: Double? = nil,
        synthSeconds: Double? = nil,
        timings: TeraLoadTimings? = nil
    ) {
        self.id = id
        self.ok = ok
        self.error = error
        self.loaded = loaded
        self.sampleRate = sampleRate
        self.sampleCount = sampleCount
        self.audioSeconds = audioSeconds
        self.synthSeconds = synthSeconds
        self.timings = timings
    }
}

public enum TeraFrameError: Error, LocalizedError, Equatable {
    case eof
    case frameTooLarge(Int)
    case ioFailed(Int32)
    case invalidPayloadSize(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .eof: return "Tera helper stream closed"
        case .frameTooLarge(let size): return "Tera helper frame too large (\(size) bytes)"
        case .ioFailed(let code): return "Tera helper I/O error (errno \(code))"
        case .invalidPayloadSize(let expected, let actual):
            return "Tera helper payload size mismatch (expected \(expected), got \(actual))"
        }
    }
}

#if os(macOS)
/// Blocking, EINTR-safe length-prefixed framing on POSIX file descriptors.
public enum TeraFrameIO {
    public static func writeRequest(_ request: TeraWorkerRequest, to fd: Int32) throws {
        let data = try JSONEncoder().encode(request)
        guard data.count <= TeraWorkerProtocol.maxHeaderBytes else {
            throw TeraFrameError.frameTooLarge(data.count)
        }
        try writeUInt32(UInt32(data.count), to: fd)
        try writeAll(data, to: fd)
    }

    public static func readRequest(from fd: Int32) throws -> TeraWorkerRequest {
        guard let len = try readUInt32OrEOF(from: fd) else {
            throw TeraFrameError.eof
        }
        guard Int(len) <= TeraWorkerProtocol.maxHeaderBytes else {
            throw TeraFrameError.frameTooLarge(Int(len))
        }
        let data = try readExact(Int(len), from: fd)
        return try JSONDecoder().decode(TeraWorkerRequest.self, from: data)
    }

    public static func writeResponse(
        _ response: TeraWorkerResponse,
        samples: [Float]? = nil,
        to fd: Int32
    ) throws {
        let header = try JSONEncoder().encode(response)
        guard header.count <= TeraWorkerProtocol.maxHeaderBytes else {
            throw TeraFrameError.frameTooLarge(header.count)
        }
        let payloadByteCount = (samples?.count ?? 0) * MemoryLayout<Float>.stride
        guard payloadByteCount <= TeraWorkerProtocol.maxPayloadBytes else {
            throw TeraFrameError.frameTooLarge(payloadByteCount)
        }
        try writeUInt32(UInt32(header.count), to: fd)
        try writeAll(header, to: fd)
        try writeUInt32(UInt32(payloadByteCount), to: fd)
        if let samples, !samples.isEmpty {
            try samples.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                try writeAll(base, count: raw.count, to: fd)
            }
        }
    }

    public static func readResponse(from fd: Int32) throws -> (TeraWorkerResponse, [Float]) {
        let headerLen = try readUInt32(from: fd)
        guard Int(headerLen) <= TeraWorkerProtocol.maxHeaderBytes else {
            throw TeraFrameError.frameTooLarge(Int(headerLen))
        }
        let headerData = try readExact(Int(headerLen), from: fd)
        let response = try JSONDecoder().decode(TeraWorkerResponse.self, from: headerData)

        let payloadLen = try readUInt32(from: fd)
        guard Int(payloadLen) <= TeraWorkerProtocol.maxPayloadBytes else {
            throw TeraFrameError.frameTooLarge(Int(payloadLen))
        }
        if payloadLen == 0 {
            return (response, [])
        }
        guard payloadLen % 4 == 0 else {
            throw TeraFrameError.invalidPayloadSize(expected: (Int(payloadLen) / 4) * 4, actual: Int(payloadLen))
        }
        let sampleCount = Int(payloadLen) / 4
        if let expected = response.sampleCount, expected != sampleCount {
            throw TeraFrameError.invalidPayloadSize(expected: expected * 4, actual: Int(payloadLen))
        }
        var samples = [Float](repeating: 0, count: sampleCount)
        try samples.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            try readExact(into: base, count: raw.count, from: fd)
        }
        return (response, samples)
    }

    private static func writeUInt32(_ value: UInt32, to fd: Int32) throws {
        var le = value.littleEndian
        try withUnsafeBytes(of: &le) { raw in
            try writeAll(raw.baseAddress!, count: 4, to: fd)
        }
    }

    private static func readUInt32OrEOF(from fd: Int32) throws -> UInt32? {
        var bytes = [UInt8](repeating: 0, count: 4)
        var offset = 0
        while offset < 4 {
            let n = bytes.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: offset), 4 - offset)
            }
            if n == 0 {
                if offset == 0 { return nil }
                throw TeraFrameError.eof
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw TeraFrameError.ioFailed(errno)
            }
            offset += n
        }
        return bytes.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
    }

    private static func readUInt32(from fd: Int32) throws -> UInt32 {
        guard let value = try readUInt32OrEOF(from: fd) else {
            throw TeraFrameError.eof
        }
        return value
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            try writeAll(raw.baseAddress!, count: raw.count, to: fd)
        }
    }

    private static func writeAll(_ base: UnsafeRawPointer, count: Int, to fd: Int32) throws {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, base.advanced(by: offset), count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                throw TeraFrameError.ioFailed(errno)
            }
            if n == 0 { throw TeraFrameError.eof }
            offset += n
        }
    }

    private static func readExact(_ count: Int, from fd: Int32) throws -> Data {
        var data = Data(count: count)
        if count == 0 { return data }
        try data.withUnsafeMutableBytes { raw in
            try readExact(into: raw.baseAddress!, count: count, from: fd)
        }
        return data
    }

    private static func readExact(into base: UnsafeMutableRawPointer, count: Int, from fd: Int32) throws {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
            if n == 0 { throw TeraFrameError.eof }
            if n < 0 {
                if errno == EINTR { continue }
                throw TeraFrameError.ioFailed(errno)
            }
            offset += n
        }
    }
}
#endif
