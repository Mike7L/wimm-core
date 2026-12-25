import WimmDomain
import WimmInfrastructure

extension RustCore.Functions {
    /// The core linked into this program.
    static let linked = Self(
        open: { wimm_core_open_v1($0) }, call: { wimm_core_call_v1($0, $1) },
        free: { wimm_core_free_v1($0) }, close: { wimm_core_close_v1($0) })
}

extension RustCore {
    /// Opened on the library.
    static let shared = RustCore(.linked, base: StoragePaths.baseDirectory())
}
