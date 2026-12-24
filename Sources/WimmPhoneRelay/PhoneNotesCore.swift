import Foundation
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
    static let shared = at(StoragePaths.baseDirectory())

    /// Nil in the simulator, for which the core is not built.
    static func at(_ base: URL, isTest: Bool = false) -> PhoneNotes? {
        #if targetEnvironment(simulator)
        return nil
        #else
        return PhoneNotes(functions: .linked, base: base, isTest: isTest)
        #endif
    }
}
