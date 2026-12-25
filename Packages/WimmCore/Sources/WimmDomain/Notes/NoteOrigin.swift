import Foundation

/// Device provenance for notes: which device created a recording or import.
/// Stored in the `.meta.json` sidecar under the "origin" key as
/// `{"platform": "macOS", "device": "Michas-MacBook-Pro"}` and carried across
/// devices by the regular sidecar sync. Absent key = unknown origin (legacy note).
public enum NoteOrigin {
    public static let metadataKey = "origin"
    public static let platformKey = "platform"
    public static let deviceKey = "device"

    #if os(macOS)
    public static let currentPlatform = "macOS"
    public static let currentDevice: String =
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    #elseif os(iOS)
    public static let currentPlatform: String =
        hardwareModel.hasPrefix("iPad") ? "iPad" : "iPhone"
    public static let currentDevice: String = hardwareModel

    private static let hardwareModel: String = {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        // The simulator reports the host CPU architecture.
        if machine == "arm64" || machine == "x86_64" {
            return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
                ?? "iPhone Simulator"
        }
        return machine
    }()
    #else
    public static let currentPlatform = "unknown"
    public static let currentDevice: String = ProcessInfo.processInfo.hostName
    #endif

    public static var metadataValue: [String: String] {
        [platformKey: currentPlatform, deviceKey: currentDevice]
    }

    /// Records the current device as the note's origin in its sidecar.
    public static func stamp(_ recordingURL: URL) {
        NoteChange.fields([metadataKey: metadataValue], of: recordingURL)
    }
}
