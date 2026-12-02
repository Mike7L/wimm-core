import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Wire protocol shared between `ParakeetWorkerClient` (in `WimmInfrastructure`) and the
/// standalone `WimmParakeet` helper process.
///
/// Framing (little-endian):
/// - Request:  `[u32 headerLen][UTF-8 JSON header][u32 payloadLen][raw bytes]`
/// - Response: `[u32 jsonLen][UTF-8 JSON response]`
///
/// For `samples`, the payload is `sampleCount` little-endian IEEE 754 `Float` values (16 kHz mono),
/// avoiding base64/JSON overhead on live refreshes (~960 KB for 15 s transfers in < 1 ms over a pipe).
public enum ParakeetWorkerProtocol {
    public static let version = 1
    public static let maxHeaderBytes = 1 * 1024 * 1024
    /// Up to 2 minutes of 16 kHz mono Float32 (~7.7 MB); real live windows are <= 15 s (~960 KB).
    public static let maxPayloadBytes = 32 * 1024 * 1024
    public static let maxResponseBytes = 16 * 1024 * 1024
}

public enum ParakeetWorkerOp: String, Codable, Sendable {
    case ping
    case preload
    case file
    case samples
    case unload
}

public enum ParakeetWorkerQoS: String, Codable, Sendable {
    case background
    case utility
    case `default`
}

public struct ParakeetWorkerRequest: Codable, Sendable, Equatable {
    public let id: UInt64
    public let op: ParakeetWorkerOp
    public let variant: String?
    public let language: String?
    public let path: String?
    public let onlyIfInstalled: Bool?
    public let qos: ParakeetWorkerQoS?
    public let sampleCount: Int?

    public init(
        id: UInt64,
        op: ParakeetWorkerOp,
        variant: String? = nil,
        language: String? = nil,
        path: String? = nil,
        onlyIfInstalled: Bool? = nil,
        qos: ParakeetWorkerQoS? = nil,
        sampleCount: Int? = nil
    ) {
        self.id = id
        self.op = op
        self.variant = variant
        self.language = language
        self.path = path
        self.onlyIfInstalled = onlyIfInstalled
        self.qos = qos
        self.sampleCount = sampleCount
    }
}

public struct ParakeetWorkerToken: Codable, Sendable, Equatable {
    public let token: String
    public let startTime: Double
    public let endTime: Double
    public let confidence: Float

    public init(token: String, startTime: Double, endTime: Double, confidence: Float) {
        self.token = token
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
    }
}

public struct ParakeetWorkerResponse: Codable, Sendable, Equatable {
    public let id: UInt64
    public let ok: Bool
    public let error: String?
    public let loaded: Bool?
    public let text: String?
    public let confidence: Float?
    public let audioSeconds: Double?
    public let processingTime: Double?
    public let tokens: [ParakeetWorkerToken]?
    public let timings: ParakeetLoadTimings?

    public init(
        id: UInt64,
        ok: Bool,
        error: String? = nil,
        loaded: Bool? = nil,
        text: String? = nil,
        confidence: Float? = nil,
        audioSeconds: Double? = nil,
        processingTime: Double? = nil,
        tokens: [ParakeetWorkerToken]? = nil,
        timings: ParakeetLoadTimings? = nil
    ) {
        self.id = id
        self.ok = ok
        self.error = error
        self.loaded = loaded
        self.text = text
        self.confidence = confidence
        self.audioSeconds = audioSeconds
        self.processingTime = processingTime
        self.tokens = tokens
        self.timings = timings
    }
}

public enum ParakeetFrameError: Error, LocalizedError, Equatable {
    case eof
    case frameTooLarge(Int)
    case ioFailed(Int32)
    case invalidPayloadSize(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .eof: return "Parakeet helper stream closed"
        case .frameTooLarge(let size): return "Parakeet helper frame too large (\(size) bytes)"
        case .ioFailed(let code): return "Parakeet helper I/O error (errno \(code))"
        case .invalidPayloadSize(let expected, let actual):
            return "Parakeet helper payload size mismatch (expected \(expected), got \(actual))"
        }
    }
}

#if os(macOS)
/// Blocking, EINTR-safe length-prefixed framing on POSIX file descriptors.
public enum ParakeetFrameIO {
    public static func writeRequest(
        _ request: ParakeetWorkerRequest,
        samples: [Float]? = nil,
        to fd: Int32
    ) throws {
        let header = try JSONEncoder().encode(request)
        guard header.count <= ParakeetWorkerProtocol.maxHeaderBytes else {
            throw ParakeetFrameError.frameTooLarge(header.count)
        }
        let payloadByteCount = (samples?.count ?? 0) * MemoryLayout<Float>.stride
        guard payloadByteCount <= ParakeetWorkerProtocol.maxPayloadBytes else {
            throw ParakeetFrameError.frameTooLarge(payloadByteCount)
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

    public static func readRequest(from fd: Int32) throws -> (ParakeetWorkerRequest, [Float]) {
        guard let headerLen = try readUInt32OrEOF(from: fd) else {
            throw ParakeetFrameError.eof
        }
        guard Int(headerLen) <= ParakeetWorkerProtocol.maxHeaderBytes else {
            throw ParakeetFrameError.frameTooLarge(Int(headerLen))
        }
        let headerData = try readExact(Int(headerLen), from: fd)
        let request = try JSONDecoder().decode(ParakeetWorkerRequest.self, from: headerData)

        let payloadLen = try readUInt32(from: fd)
        guard Int(payloadLen) <= ParakeetWorkerProtocol.maxPayloadBytes else {
            throw ParakeetFrameError.frameTooLarge(Int(payloadLen))
        }
        if payloadLen == 0 {
            if let expected = request.sampleCount, expected != 0 {
                throw ParakeetFrameError.invalidPayloadSize(expected: expected * 4, actual: 0)
            }
            return (request, [])
        }
        guard payloadLen % 4 == 0 else {
            throw ParakeetFrameError.invalidPayloadSize(expected: (Int(payloadLen) / 4) * 4, actual: Int(payloadLen))
        }
        let sampleCount = Int(payloadLen) / 4
        if let expected = request.sampleCount, expected != sampleCount {
            throw ParakeetFrameError.invalidPayloadSize(expected: expected * 4, actual: Int(payloadLen))
        }
        var samples = [Float](repeating: 0, count: sampleCount)
        try samples.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            try readExact(into: base, count: raw.count, from: fd)
        }
        return (request, samples)
    }

    public static func writeResponse(_ response: ParakeetWorkerResponse, to fd: Int32) throws {
        let data = try JSONEncoder().encode(response)
        guard data.count <= ParakeetWorkerProtocol.maxResponseBytes else {
            throw ParakeetFrameError.frameTooLarge(data.count)
        }
        try writeUInt32(UInt32(data.count), to: fd)
        try writeAll(data, to: fd)
    }

    public static func readResponse(from fd: Int32) throws -> ParakeetWorkerResponse {
        let len = try readUInt32(from: fd)
        guard Int(len) <= ParakeetWorkerProtocol.maxResponseBytes else {
            throw ParakeetFrameError.frameTooLarge(Int(len))
        }
        let data = try readExact(Int(len), from: fd)
        return try JSONDecoder().decode(ParakeetWorkerResponse.self, from: data)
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
                throw ParakeetFrameError.eof
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw ParakeetFrameError.ioFailed(errno)
            }
            offset += n
        }
        return bytes.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
    }

    private static func readUInt32(from fd: Int32) throws -> UInt32 {
        guard let value = try readUInt32OrEOF(from: fd) else {
            throw ParakeetFrameError.eof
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
                throw ParakeetFrameError.ioFailed(errno)
            }
            if n == 0 { throw ParakeetFrameError.eof }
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
            if n == 0 { throw ParakeetFrameError.eof }
            if n < 0 {
                if errno == EINTR { continue }
                throw ParakeetFrameError.ioFailed(errno)
            }
            offset += n
        }
    }
}
#endif
