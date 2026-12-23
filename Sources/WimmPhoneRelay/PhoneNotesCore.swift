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

extension PhoneNotes {
    /// Nil in the simulator, for which the core is not built.
    static let shared: PhoneNotes? = {
        #if targetEnvironment(simulator)
        return nil
        #else
        return PhoneNotes(functions: .linked, base: StoragePaths.baseDirectory())
        #endif
    }()
}
