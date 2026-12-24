import WimmDomain
import WimmInfrastructure

#if !targetEnvironment(simulator)
extension RustCore.Functions {
    /// The core linked into this program.
    static let linked = Self(
        open: { wimm_core_open_v1($0) }, call: { wimm_core_call_v1($0, $1) },
        free: { wimm_core_free_v1($0) }, close: { wimm_core_close_v1($0) })
}
#endif

extension RustCore {
    /// Opened on the library. Nil in the simulator, for which the core is not built.
    static let shared: RustCore? = {
        #if targetEnvironment(simulator)
        return nil
        #else
        return RustCore(.linked, base: StoragePaths.baseDirectory())
        #endif
    }()
}
