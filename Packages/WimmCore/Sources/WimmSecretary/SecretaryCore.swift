import Foundation
import WimmDomain
import WimmInfrastructure

/// The secretary's operations in the Rust core (`Rust/crates/wimm-core/src/studio.rs`).
public enum SecretaryCore {
    /// What this program needs of the library; `SECRETARY_INTERFACE` there says what it has.
    static let interface = 12

    private struct Question: RustCoreRequest { let op = "interface" }
    private struct Answer: Decodable { let secretary: Int }

    /// Refuses a library older than this program: `wimm-cli` finds its copy on disk.
    public static func check(_ core: RustCore) throws {
        let found: Answer
        do { found = try core.call(Question()) } catch let error as NoteReadError where error.code == "unknown_op" { throw Failure.outdated }
        guard found.secretary >= interface else { throw Failure.outdated }
    }

    public enum Failure: LocalizedError, Equatable {
        case outdated, missing, refused(String)

        public var errorDescription: String? {
            switch self {
            case .outdated: "libwimm_core.dylib is older than this program; run scripts/make_cli.sh"
            case .missing: "the secretary needs the Rust core, and this program has none"
            case .refused(let reason): reason
            }
        }
    }
}
