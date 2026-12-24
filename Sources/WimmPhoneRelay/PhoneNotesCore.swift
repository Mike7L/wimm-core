import Foundation
import WimmDomain
import WimmInfrastructure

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
