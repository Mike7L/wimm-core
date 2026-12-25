import Foundation
import WimmInfrastructure
import WimmDomain

public enum TranscriptionSupport {
    public static func classify(_ error: Error) -> TranscriptionFailureReason {
        if error is CancellationError { return .cancelled }
        if PrivateMode.isRefusal(error) { return .privateMode }
        if (error as? URLError) != nil { return .network }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain { return .decoding }
        if ns.domain == ErrorDomain.noText { return .empty }
        if ns.domain == ErrorDomain.badStatus {
            if ns.code == 429 { return .rateLimited }
            if ns.code == 401 || ns.code == 403 { return .permissionDenied }
            if ns.code == 413 { return .tooLarge }
            if ns.code == 415 { return .notSupported }
            if ns.code == 400 {
                let message = ((ns.userInfo[NSLocalizedDescriptionKey] as? String) ?? "").lowercased()
                if message.contains("invalid input")
                    || message.contains("does not support")
                    || message.contains("unsupported") {
                    return .notSupported
                }
            }
            if ns.code == 503 || (ns.userInfo["GStatus"] as? String) == "UNAVAILABLE" { return .temporaryUnavailable }
            if (ns.userInfo["GStatus"] as? String) == "RESOURCE_EXHAUSTED" { return .rateLimited }
            if (ns.userInfo["GStatus"] as? String) == "INVALID_ARGUMENT" {
                let message = (ns.userInfo[NSLocalizedDescriptionKey] as? String) ?? ""
                if message.lowercased().contains("too large") || message.lowercased().contains("exceeds") { return .tooLarge }
            }
            return .badStatus
        }
        if String(describing: error).contains("empty") { return .empty }
        return .unknown
    }

    public static func shouldRotate(after error: Error, reason: TranscriptionFailureReason) -> Bool {
        switch reason {
        case .permissionDenied, .rateLimited, .temporaryUnavailable, .badStatus:
            return true
        default:
            if let ns = error as NSError?, ns.domain == ErrorDomain.badStatus, (500...599).contains(ns.code) {
                return true
            }
            return false
        }
    }
}
