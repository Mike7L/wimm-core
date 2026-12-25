#if os(macOS)
import IOKit

/// The lid of a MacBook. While it is closed the hardware cuts the built-in
/// microphone off: the device stays listed and running, but gives exact zeros.
public enum MacLid {
    /// False on a Mac without a lid.
    public static func isClosed() -> Bool {
        let root = IOServiceGetMatchingService(0, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let state = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return state?.takeRetainedValue() as? Bool ?? false
    }
}
#endif
