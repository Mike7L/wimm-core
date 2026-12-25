import Foundation
import WimmDomain
import WimmInfrastructure

extension PhoneNotes {
    static let shared = at(StoragePaths.baseDirectory())

    static func at(_ base: URL, isTest: Bool = false) -> PhoneNotes? {
        PhoneNotes(functions: .linked, base: base, isTest: isTest)
    }
}
