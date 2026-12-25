import Darwin
import Foundation
import os

/// Why notes could not be read through the Rust core. `code` is one of the core's
/// own error codes (`studio.rs`) or `bad_reply`, never note text, a path or an ID.
public struct NoteReadError: LocalizedError, Equatable {
    public let code: String
    public init(code: String) { self.code = code }
    public var errorDescription: String? { "Заметки сейчас не читаются (\(code))." }
}

/// The core's own sentence on why it did not do what was asked, for the person who reads it.
public struct CoreRefusal: LocalizedError, Equatable {
    public let reason: String
    /// Names the case, where the program itself acts on it (a write of the document).
    public let code: String?
    public init(reason: String, code: String? = nil) { self.reason = reason; self.code = code }
    public var errorDescription: String? { reason }
}

/// A request names its operation. Absent fields are left out: the core refuses a
/// field it does not know.
public protocol RustCoreRequest: Encodable {
    var op: String { get }
}

/// The Rust core (`Rust/crates/wimm-core/src/studio.rs`) opened on one library,
/// closed when its last owner lets go. It allows calls from several threads.
/// Studio loads the library from its bundle; the iPhone app and its notification
/// and share extensions link it and pass the functions in, so targets without the
/// library still link this package.
public final class RustCore: @unchecked Sendable {
    /// The core's C functions.
    public struct Functions: Sendable {
        public typealias Open = @convention(c) @Sendable (UnsafePointer<CChar>) -> OpaquePointer?
        public typealias Call = @convention(c) @Sendable (OpaquePointer, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
        public typealias Free = @convention(c) @Sendable (UnsafeMutablePointer<CChar>) -> Void
        public typealias Close = @convention(c) @Sendable (OpaquePointer) -> Void
        let open: Open
        let call: Call
        let free: Free
        let close: Close

        public init(open: @escaping Open, call: @escaping Call, free: @escaping Free, close: @escaping Close) {
            self.open = open
            self.call = call
            self.free = free
            self.close = close
        }

        #if os(macOS)
        /// Why the library did not load: the system's reason or the missing function.
        public struct LoadError: LocalizedError {
            public let errorDescription: String?
        }

        /// The functions of a library on disk, which then stays loaded.
        public init(library url: URL) throws {
            guard let image = dlopen(url.path, RTLD_LOCAL | RTLD_NOW) else {
                throw LoadError(errorDescription: dlerror().map { String(cString: $0) } ?? "dlopen failed")
            }
            func symbol(_ name: String) throws -> UnsafeMutableRawPointer {
                guard let found = dlsym(image, name) else { throw LoadError(errorDescription: "no function \(name)") }
                return found
            }
            do {
                self.init(
                    open: unsafeBitCast(try symbol("wimm_core_open_v1"), to: Open.self),
                    call: unsafeBitCast(try symbol("wimm_core_call_v1"), to: Call.self),
                    free: unsafeBitCast(try symbol("wimm_core_free_v1"), to: Free.self),
                    close: unsafeBitCast(try symbol("wimm_core_close_v1"), to: Close.self))
            } catch {
                dlclose(image)
                throw error
            }
        }
        #endif
    }

    private static let shared = OSAllocatedUnfairLock<RustCore?>(initialState: nil)

    /// The core on the library that this program works on, for code that no one hands one. Set once, at the start.
    public static var current: RustCore? {
        get { shared.withLock { $0 } }
        set { shared.withLock { $0 = newValue } }
    }

    private struct Reply<Answer: Decodable>: Decodable {
        struct Failure: Decodable { let code: String }
        let ok: Answer?
        let error: Failure?
    }

    private struct Told<Answer: Decodable>: Decodable {
        let result: Result<Answer, CoreRefusal>
        private enum CodingKeys: CodingKey { case refused, reason }

        init(from decoder: Decoder) throws {
            if let fields = try? decoder.container(keyedBy: CodingKeys.self), let refused = try? fields.decode(String.self, forKey: .refused) {
                let reason = try? fields.decode(String.self, forKey: .reason)
                result = .failure(CoreRefusal(reason: reason ?? refused, code: reason == nil ? nil : refused))
            } else {
                result = .success(try Answer(from: decoder))
            }
        }
    }

    private let pointer: OpaquePointer
    private let functions: Functions

    public init?(_ functions: Functions, base: URL) {
        guard let pointer = functions.open(base.path) else { return nil }
        self.pointer = pointer
        self.functions = functions
    }

    deinit { functions.close(pointer) }

    /// The answer's `ok` part. An error answer throws and is logged by its code.
    public func call<Answer: Decodable>(_ request: some RustCoreRequest) throws -> Answer {
        try call(request.op) { try JSONEncoder().encode(request) }
    }

    /// The same for a request that carries JSON values of a sidecar.
    public func call<Answer: Decodable>(_ op: String, object request: [String: Any]) throws -> Answer {
        try call(op) {
            // `JSONSerialization` raises an exception, no Swift error, on what is no JSON value.
            guard JSONSerialization.isValidJSONObject(request) else { throw NoteReadError(code: "invalid_request") }
            return try JSONSerialization.data(withJSONObject: request.merging(["op": op]) { $1 })
        }
    }

    /// For an operation that may answer `{"refused": "..."}`, which is thrown as a `CoreRefusal`.
    public func ask<Answer: Decodable>(_ op: String, _ request: [String: Any] = [:]) throws -> Answer {
        let told: Told<Answer> = try call(op, object: request)
        return try told.result.get()
    }

    private func call<Answer: Decodable>(_ op: String, _ request: () throws -> Data) throws -> Answer {
        do {
            let json = String(decoding: try request(), as: UTF8.self)
            guard let reply = functions.call(pointer, json) else { throw NoteReadError(code: "internal") }
            defer { functions.free(reply) }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            // A decoding error can quote the answer, so only its fact is passed on.
            guard let answer = try? decoder.decode(Reply<Answer>.self, from: Data(bytes: reply, count: strlen(reply))) else {
                throw NoteReadError(code: "bad_reply")
            }
            if let ok = answer.ok { return ok }
            throw NoteReadError(code: answer.error?.code ?? "bad_reply")
        } catch let error as NoteReadError {
            log("[Notes] rust_failed op=\(op) code=\(error.code)")
            if error.code == "private_mode" { throw PrivateModeError.cloudRequestRefused("a note request") }
            throw error
        }
    }
}

public enum PrivateModeError: LocalizedError, Equatable, Sendable {
    case cloudRequestRefused(String)

    public var errorDescription: String? {
        switch self {
        case .cloudRequestRefused(let what):
            return "Private mode: \(what) was not sent to the cloud."
        }
    }
}
